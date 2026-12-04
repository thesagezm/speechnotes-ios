import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A parsed syndication feed — RSS 2.0, Atom, RSS 1.0 (RDF) or JSON Feed.
///
/// Why this exists: a feed URL used to be imported as if it were a web
/// PAGE. Readability found no article in it, the importer fell through to
/// a regex tag-stripper, and the user got a wall of raw XML. The readers
/// that get feeds right (Feeder, ReadYou, CapyReader, Twine) all follow
/// the same three rules, and the first of them is FEED-FIRST: a feed is
/// parsed as a feed, never scraped as a page.
///
/// The parser is pure logic — Foundation's XMLParser (FoundationXML on
/// Linux, the same module EpubTocParser uses) and JSONSerialization — so
/// it is unit-testable in CI without a network or a web view.
public struct Feed: Equatable {

    /// Which dialect the document was.
    public enum Format: String, Equatable {
        case rss
        case atom
        case rdf
        case jsonFeed = "json"
    }

    /// One item of the feed.
    public struct Entry: Equatable {
        public var title: String
        /// The entry's own page — the link the reader would open.
        public var link: URL?
        /// When it was published (parsed; nil when the date was absent or
        /// in a format nobody uses).
        public var published: Date?
        public var author: String?
        /// The SHORT form (RSS `description`, Atom `summary`).
        public var summary: String?
        /// The LONG form (RSS `content:encoded`, Atom `content`, JSON
        /// Feed `content_html`). HTML, not markdown — the caller runs the
        /// HTML through the app's own walker.
        public var content: String?
        /// An image belonging to the entry (enclosure, media:content,
        /// media:thumbnail, JSON Feed `image`, or the first `<img>` in the
        /// body).
        public var imageURL: URL?

        public init(
            title: String,
            link: URL? = nil,
            published: Date? = nil,
            author: String? = nil,
            summary: String? = nil,
            content: String? = nil,
            imageURL: URL? = nil
        ) {
            self.title = title
            self.link = link
            self.published = published
            self.author = author
            self.summary = summary
            self.content = content
            self.imageURL = imageURL
        }

        /// The entry's body, preferring the long form. A feed that carries
        /// only a summary gets its full text extracted from the entry's
        /// own page by the caller — the third rule of the good readers.
        public var bodyHTML: String {
            if let content, !content.isEmpty { return content }
            if let summary, !summary.isEmpty { return summary }
            return ""
        }

        /// True when the entry carries no real body — the cue to go and
        /// fetch the entry's page for the full text.
        public var needsFullText: Bool {
            let body = bodyHTML
            if body.isEmpty { return true }
            // A summary is a teaser: a few hundred characters of an
            // article is a teaser, not the article.
            return summary != nil
                && content == nil
                && body.count < 1200
        }
    }

    public var title: String
    public var link: URL?
    public var entries: [Entry]
    public var format: Format

    public init(title: String, link: URL? = nil, entries: [Entry], format: Format) {
        self.title = title
        self.link = link
        self.entries = entries
        self.format = format
    }
}

/// Parses syndication feeds into `Feed` values.
///
/// Four dialects, one entry point:
///
/// * **RSS 2.0** — `<rss><channel><item>` with `description`,
///   `content:encoded`, `pubDate`, `author`, `enclosure`, `media:content`.
/// * **Atom** — `<feed><entry>` with `summary`, `content`, `published`,
///   `updated`, `<author><name>`, `rel="alternate"` links.
/// * **RSS 1.0 / RDF** — `<rdf:RDF>` with `<item>` siblings of `<channel>`
///   (the channel's `<items>` list is advisory; the items themselves are
///   the truth).
/// * **JSON Feed** — `{"title": …, "items": [...]}` (version 1 / 1.1).
public enum FeedParser {

    /// The most entries a feed import keeps. A feed with 5 000 items is
    /// an archive, not something to read in one note.
    public static let maxEntries = 100

    // MARK: - Detection

    /// Whether a payload LOOKS like a feed. The content type is the first
    /// signal, the first bytes the fallback (servers mislabel feeds more
    /// often than they mislabel pages).
    public static func isFeed(contentType: String?, data: Data) -> Bool {
        let type = (contentType ?? "").lowercased()
        if type.contains("rss") || type.contains("atom") || type.contains("rdf")
            || type.contains("feed+json") || type.contains("jsonfeed") {
            return true
        }
        return looksLikeFeed(data)
    }

    /// Sniffs the document's first bytes: `<rss`, `<feed`, `<rdf:RDF` or a
    /// JSON object with a `version`/`items` shape.
    public static func looksLikeFeed(_ data: Data) -> Bool {
        guard let head = String(data: data.prefix(2048), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !head.isEmpty else {
            return false
        }
        // An XML PROLOGUE ("<?xml … ?>") says nothing about the document —
        // an XHTML page has one too. The ROOT ELEMENT is the signal, so the
        // prologue and any doctype/comment are stepped over first.
        var body = Substring(head)
        while body.hasPrefix("<?") || body.hasPrefix("<!") {
            guard let end = body.firstIndex(of: ">") else { return false }
            body = body[body.index(after: end)...]
            body = body.drop(while: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" })
        }
        if body.hasPrefix("<rss") || body.hasPrefix("<feed")
            || body.hasPrefix("<rdf:rdf") {
            return true
        }
        if head.hasPrefix("{") {
            return head.contains("\"items\"") || head.contains("\"version\"")
        }
        return false
    }

    // MARK: - Parsing

    /// Parses a feed payload. Returns nil when the payload is not a feed
    /// this parser understands — the caller then treats it as a page.
    public static func parse(data: Data) -> Feed? {
        // JSON Feed first: its sniffing is unambiguous and JSON is not XML.
        if let feed = parseJSONFeed(data) { return feed }
        guard let xml = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) else { return nil }
        return parse(xml: xml)
    }

    /// Parses a feed from its text form.
    public static func parse(xml text: String) -> Feed? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{") {
            if let feed = parseJSONFeed(Data(trimmed.utf8)) { return feed }
        }
        guard let root = XMLTree.parse(sanitizeEntities(trimmed)) else { return nil }
        // The RDF document's root is `rdf:RDF` (prefix included — see
        // XMLTree.Node.name), so the family is matched by prefix.
        if root.name == "rss" || root.name == "channel" || root.name.hasPrefix("rdf") {
            return parseRSS(root)
        }
        if root.name == "feed" {
            return parseAtom(root)
        }
        return nil
    }

    /// Replaces the HTML named entities feeds use with numeric character
    /// references.
    ///
    /// WHY: XML knows five entities (`& < > " &apos;`) and
    /// no more. A feed whose description carries `&nbsp;` or `&mdash;` is
    /// not valid XML, and `XMLParser` rejects the WHOLE document on the
    /// first undefined entity — one `&nbsp;` in one entry and the feed
    /// imports as nothing. Numeric references are valid everywhere, so the
    /// common named entities become numbers and the rest lose their
    /// ampersand (the text they stood for is punctuation, not content).
    ///
    /// A BARE ampersand ("Tom & Jerry") is text and is left alone: only a
    /// reference that really looks like one — `&name;`, `&#123;`,
    /// `&#xAB;` — is touched.
    static func sanitizeEntities(_ xml: String) -> String {
        var out = xml
        let known: [String: String] = [
            "nbsp": "&#160;", "copy": "&#169;", "reg": "&#174;", "trade": "&#8482;",
            "hellip": "&#8230;", "mdash": "&#8212;", "ndash": "&#8211;",
            "lsquo": "&#8216;", "rsquo": "&#8217;", "ldquo": "&#8220;", "rdquo": "&#8221;",
            "bull": "&#8226;", "middot": "&#183;", "deg": "&#176;",
            "laquo": "&#171;", "raquo": "&#187;", "eacute": "&#233;", "egrave": "&#232;",
            "uuml": "&#252;", "ouml": "&#246;", "auml": "&#228;", "szlig": "&#223;",
            "euro": "&#8364;", "pound": "&#163;", "yen": "&#165;", "cent": "&#162;",
            "sect": "&#167;", "para": "&#182;", "dagger": "&#8224;", "permil": "&#8240;",
            "prime": "&#8242;", "lsaquo": "&#8249;", "rsaquo": "&#8250;",
            "times": "&#215;", "divide": "&#247;", "plusmn": "&#177;"
        ]
        for (name, replacement) in known {
            out = out.replacingOccurrences(of: "&\(name);", with: replacement, options: .caseInsensitive)
        }
        // Whatever named entity is left (and is not one of XML's five) is
        // replaced by a space — the document must stay parseable.
        let xmlFive: Set<String> = ["amp", "lt", "gt", "quot", "apos"]
        var result = ""
        result.reserveCapacity(out.count)
        var rest = Substring(out)
        while let amp = rest.firstIndex(of: "&") {
            result += rest[rest.startIndex..<amp]
            let after = rest[rest.index(after: amp)...]
            // A numeric reference is always valid — keep it.
            if after.hasPrefix("#") {
                if let semicolon = after.firstIndex(of: ";") {
                    result += "&" + after[after.startIndex..<semicolon] + ";"
                    rest = after[after.index(after: semicolon)...]
                    continue
                }
            }
            // A named reference: letters and digits, then a semicolon.
            let nameEnd = after.firstIndex(where: { !($0.isLetter || $0.isNumber) })
            if let nameEnd, nameEnd < after.endIndex, after[nameEnd] == ";" {
                let name = String(after[after.startIndex..<nameEnd])
                if xmlFive.contains(name.lowercased()) {
                    result += "&" + name + ";"
                } else {
                    result += " "
                }
                rest = after[after.index(after: nameEnd)...]
                continue
            }
            // A bare ampersand: not an entity — but XML forbids a raw "&"
            // in its text, and one unescaped ampersand rejects the WHOLE
            // document. Escaped, the parser decodes it back to "&".
            result += "&amp;"
            rest = after
        }
        result += rest
        return result
    }

    // MARK: - RSS 2.0 / RDF

    private static func parseRSS(_ root: XMLTree.Node) -> Feed? {
        // RSS 2.0 nests the channel inside <rss> AND the items inside the
        // channel; RSS 1.0 puts the items BESIDE the channel. Both shapes
        // are collected, in document order.
        let channel = root.name == "channel" ? root : root.child("channel")
        var items: [XMLTree.Node] = []
        collectItems(in: root, into: &items)
        let feedTitle = channel?.text("title") ?? root.text("title") ?? ""
        let link = URL(string: channel?.text("link") ?? root.text("link") ?? "")
        var entries: [Feed.Entry] = []
        for item in items.prefix(maxEntries) {
            let title = item.text("title") ?? ""
            let itemLink = URL(string: item.text("link") ?? "")
            // The BODY fields keep their markup: a description is HTML,
            // and the walker downstream needs the tags.
            let summary = item.markup("description")
            // `content:encoded` carries the PREFIX: `content` alone is
            // Atom's element, and an RSS item that has both must not lose
            // its full body to a name clash.
            let content = item.markup("content:encoded", "encoded")
            let date = item.text("pubdate", "dc:date", "date")
            let author = item.text("author", "dc:creator")
            let image = imageURL(in: item) ?? firstImageURL(in: content ?? summary ?? "")
            entries.append(Feed.Entry(
                title: title,
                link: itemLink,
                published: parseDate(date),
                author: author?.isEmpty == true ? nil : author,
                summary: summary?.isEmpty == true ? nil : summary,
                content: content?.isEmpty == true ? nil : content,
                imageURL: image
            ))
        }
        guard !entries.isEmpty else { return nil }
        let isRDF = root.name.hasPrefix("rdf")
        return Feed(title: feedTitle, link: link, entries: entries, format: isRDF ? .rdf : .rss)
    }

    /// Collects the `<item>` elements of an RSS/RDF document, wherever
    /// they sit: inside the channel (RSS 2.0) or beside it (RDF).
    private static func collectItems(in node: XMLTree.Node, into items: inout [XMLTree.Node]) {
        for child in node.children {
            if child.name == "item" {
                items.append(child)
            } else if child.name == "channel" {
                collectItems(in: child, into: &items)
            }
        }
    }

    // MARK: - Atom

    private static func parseAtom(_ root: XMLTree.Node) -> Feed? {
        let title = root.text("title") ?? ""
        // Atom links carry their role in `rel`; the alternate one is the
        // page a reader would open.
        let link = root.children
            .filter { $0.name == "link" }
            .first { ($0.attribute("rel") ?? "alternate") == "alternate" }
            .flatMap { URL(string: $0.attribute("href") ?? "") }
            ?? root.children.first { $0.name == "link" }
                .flatMap { URL(string: $0.attribute("href") ?? "") }
        var entries: [Feed.Entry] = []
        for entry in root.children.filter({ $0.name == "entry" }).prefix(maxEntries) {
            let entryTitle = entry.text("title") ?? ""
            let entryLink = entry.children
                .filter { $0.name == "link" }
                .first { ($0.attribute("rel") ?? "alternate") == "alternate" }
                .flatMap { URL(string: $0.attribute("href") ?? "") }
                ?? entry.children.first { $0.name == "link" }
                    .flatMap { URL(string: $0.attribute("href") ?? "") }
            let summary = entry.markup("summary")
            let content = entry.markup("content")
            let date = entry.text("published", "updated", "issued")
            let author = entry.child("author")?.text("name")
                ?? entry.text("dc:creator")
                ?? entry.text("author")
            let image = imageURL(in: entry) ?? firstImageURL(in: content ?? summary ?? "")
            entries.append(Feed.Entry(
                title: entryTitle,
                link: entryLink,
                published: parseDate(date),
                author: author?.isEmpty == true ? nil : author,
                summary: summary?.isEmpty == true ? nil : summary,
                content: content?.isEmpty == true ? nil : content,
                imageURL: image
            ))
        }
        guard !entries.isEmpty else { return nil }
        return Feed(title: title, link: link, entries: entries, format: .atom)
    }

    // MARK: - JSON Feed

    private static func parseJSONFeed(_ data: Data) -> Feed? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else { return nil }
        // JSON Feed is identified by its `items` array; a random JSON
        // document must not be mistaken for one.
        guard let items = root["items"] as? [[String: Any]] else { return nil }
        let title = root["title"] as? String ?? ""
        let link = (root["home_page_url"] as? String).flatMap { URL(string: $0) }
        var entries: [Feed.Entry] = []
        for item in items.prefix(maxEntries) {
            let itemTitle = item["title"] as? String ?? ""
            let itemLink = (item["url"] as? String).flatMap { URL(string: $0) }
            let date = item["date_published"] as? String ?? item["date_modified"] as? String
            let author = (item["author"] as? [String: Any])?["name"] as? String
                ?? (item["authors"] as? [[String: Any]])?.first?["name"] as? String
            let content = item["content_html"] as? String
            let summary = item["summary"] as? String
            var image = (item["image"] as? String).flatMap { URL(string: $0) }
            if image == nil, let attachments = item["attachments"] as? [[String: Any]] {
                image = attachments
                    .first { ($0["mime_type"] as? String)?.hasPrefix("image/") == true }
                    .flatMap { ($0["url"] as? String).flatMap { URL(string: $0) } }
            }
            if image == nil { image = firstImageURL(in: content ?? summary ?? "") }
            entries.append(Feed.Entry(
                title: itemTitle,
                link: itemLink,
                published: parseDate(date),
                author: author,
                summary: summary,
                content: content,
                imageURL: image
            ))
        }
        guard !entries.isEmpty else { return nil }
        return Feed(title: title, link: link, entries: entries, format: .jsonFeed)
    }

    // MARK: - Helpers

    /// The first image inside a body — a feed entry's picture, when the
    /// feed does not declare one in a metadata element.
    static func firstImageURL(in html: String) -> URL? {
        guard let tag = html.range(of: "<img", options: .caseInsensitive) else { return nil }
        // The search stays INSIDE the tag: an attribute value that
        // happens to read "src=" (or a later element's `src=`) must not
        // be mistaken for this image's address.
        let tagEnd = html[tag.lowerBound...].firstIndex(of: ">") ?? html.endIndex
        let inside = html[tag.lowerBound..<tagEnd]
        guard let srcRange = inside.range(of: "src=", options: .caseInsensitive) else { return nil }
        let afterSrc = inside[srcRange.upperBound...]
        guard let quote = afterSrc.first, quote == "\"" || quote == "'" else {
            // An unquoted address: it runs to the next space or the end
            // of the tag.
            let end = afterSrc.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? afterSrc.endIndex
            let raw = String(afterSrc[afterSrc.startIndex..<end])
            return raw.isEmpty ? nil : URL(string: raw)
        }
        let rest = afterSrc.dropFirst()
        guard let end = rest.firstIndex(of: quote) else { return nil }
        let raw = String(rest[rest.startIndex..<end])
        return URL(string: raw)
    }

    /// An image declared in a feed element's metadata: `enclosure`,
    /// `media:content`, `media:thumbnail`, `itunes:image`.
    private static func imageURL(in node: XMLTree.Node) -> URL? {
        for name in ["enclosure", "media:content", "media:thumbnail", "itunes:image"] {
            guard let child = node.child(name) else { continue }
            if let url = child.attribute("url"), !url.isEmpty, let parsed = URL(string: url) {
                // An enclosure that is not an image (an audio file, a PDF)
                // is not the entry's picture.
                let type = child.attribute("type")?.lowercased() ?? ""
                if name == "enclosure", !type.isEmpty, !type.hasPrefix("image/") { continue }
                return parsed
            }
        }
        return nil
    }

    /// RFC 822 (RSS) and ISO 8601 (Atom, JSON Feed) dates. Both are
    /// formats feeds actually use, and both are cheap to accept.
    public static func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // RFC 822 with a numeric offset ("+0200") and the named-zone form
        // ("GMT", "EST") — DateFormatter's `Z`/`zzz` cover both.
        let rfc = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, dd MMM yyyy HH:mm Z",
            "dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss Z"
        ]
        for format in rfc {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        if let date = ISO8601DateFormatter().date(from: trimmed) { return date }
        // ISO 8601 with fractional seconds — the JSON Feed writers' habit.
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        return nil
    }
}

// MARK: - A tiny XML tree

/// A minimal element tree, built by `XMLParser`.
///
/// The feed formats differ in shape but not in vocabulary: a title, a
/// link, a body, a date. A tree keeps the four parsers (RSS, Atom, RDF,
/// and the same code for all three) to one walk each, and it makes the
/// namespace prefixes ordinary strings (`content:encoded` is looked up by
/// that name, because that is what the document says).
enum XMLTree {

    final class Node {
        /// The element's name, lowercased, PREFIX INCLUDED.
        ///
        /// The prefix stays because it is the only thing that tells
        /// `content:encoded` (RSS's full body) from `content` (Atom's
        /// full body) — the two live in different feeds and mean the same
        /// thing, and dropping the prefix would make them collide.
        let name: String
        /// Attributes by name, lowercased.
        var attributes: [String: String] = [:]
        var children: [Node] = []
        /// The element's own character data (not yet collapsed).
        var rawText: String = ""
        /// The element's CDATA sections, concatenated.
        ///
        /// A feed wraps its HTML body in `<![CDATA[ … ]]>` — that is how
        /// the HTML survives XML at all. Without capturing it, the body
        /// came back as the XML parser's view of markup, which is to say
        /// with the tags stripped.
        var cdata: String = ""
        /// The element's text: its own characters plus its children's,
        /// whitespace-collapsed. The children's text counts because a feed
        /// writes `<content type="xhtml"><div>…</div></content>` as real
        /// elements — the body has to survive that.
        var text: String = ""
        /// The element's inner MARKUP — the body as HTML, tags and all.
        ///
        /// WHY two shapes: `text` is what a TITLE wants (no tags), while a
        /// DESCRIPTION / `content:encoded` is HTML that the importer
        /// later runs through the app's own DOM→markdown walker. The tags
        /// are the whole point there, so they are rebuilt from the parsed
        /// children when the feed wrote raw HTML inside the element.
        var markup: String = ""

        init(name: String) {
            self.name = name
        }

        /// The first child with that name.
        func child(_ name: String) -> Node? {
            children.first { $0.name == name.lowercased() }
        }

        /// All children with that name.
        func childrenNamed(_ name: String) -> [Node] {
            let wanted = name.lowercased()
            return children.filter { $0.name == wanted }
        }

        /// An attribute by name.
        func attribute(_ name: String) -> String? {
            attributes[name.lowercased()]
        }

        /// The first child's text, for the given name(s). The first name
        /// that matches wins — the caller lists the fallbacks in order of
        /// preference (`pubDate`, then `dc:date`).
        func text(_ names: String...) -> String? {
            for name in names {
                if let value = child(name)?.text, !value.isEmpty { return value }
            }
            return nil
        }

        /// The first child's MARKUP, for the given name(s) — the body
        /// fields (`description`, `content:encoded`, `summary`,
        /// `content`), which are HTML and must keep their tags.
        func markup(_ names: String...) -> String? {
            for name in names {
                if let value = child(name)?.markup, !value.isEmpty { return value }
            }
            return nil
        }

        /// The node as it would be written back out — used to rebuild the
        /// HTML a feed wrote raw inside a body element.
        var outerMarkup: String {
            var attrs = ""
            for key in attributes.keys.sorted() {
                // Single quotes in the rebuilt tag: the attribute value is
                // a URL or a language tag, and a single quote in one of
                // them is far rarer than a double quote.
                let value = attributes[key] ?? ""
                attrs += " \(key)='\(value)'"
            }
            return "<\(name)\(attrs)>\(markup)</\(name)>"
        }
    }

    /// Parses XML into a tree. Returns nil when the document is not XML.
    static func parse(_ xml: String) -> Node? {
        let builder = Builder()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = builder
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        guard parser.parse() else { return nil }
        return builder.root
    }

    /// The XMLParser delegate: a stack of open elements.
    private final class Builder: NSObject, XMLParserDelegate {
        var root: Node?
        private var stack: [Node] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let node = Node(name: elementName.lowercased())
            for (key, value) in attributeDict {
                node.attributes[key.lowercased()] = value
            }
            if let parent = stack.last {
                parent.children.append(node)
            } else if root == nil {
                root = node
            }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            // The characters belong to the INNERMOST open element — a
            // shared buffer would lose the text before a child element
            // ("Hello <b>world</b>" → "world" only).
            stack.last?.rawText += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            // A CDATA section is the feed's way of carrying HTML through
            // XML. It is kept verbatim — it IS the body.
            if let text = String(data: CDATABlock, encoding: .utf8) {
                stack.last?.cdata += text
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard let node = stack.popLast() else { return }
            let childText = node.children.map(\.text).joined(separator: " ")
            node.text = XMLTree.collapse(node.rawText + " " + childText)
            // The MARKUP: the CDATA verbatim when there is one, otherwise
            // the element's own characters plus its children written back
            // out as markup (a feed that wrote raw HTML inside
            // `<content>` — the XML parser sees tags, so the tags are put
            // back).
            let inner: String
            if node.cdata.isEmpty {
                inner = node.rawText + node.children.map(\.outerMarkup).joined()
            } else {
                inner = node.cdata
            }
            node.markup = XMLTree.collapse(inner)
        }
    }

    /// Collapses the whitespace runs an XML document is full of.
    static func collapse(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
