import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// One row of a table of contents, as the TOC document describes it.
///
/// The row keeps the `#anchor` its href carried (`fragment`) and the
/// document it points at (`href`, fragment stripped). The anchor is what
/// makes a row land ON a section instead of at the top of its chapter —
/// without it, a contents row that names "Growth and Development" opens
/// the whole chapter and the reader has to hunt for the part they picked.
public struct EpubTocRow: Equatable {
    public let label: String
    /// The document the row points at — a zip entry path, fragment stripped.
    public let href: String
    /// The `#anchor` the row's href carried, if any.
    public let fragment: String?
    /// Nesting level from the TOC document (0 = top).
    public let depth: Int

    public init(label: String, href: String, fragment: String? = nil, depth: Int) {
        self.label = label
        self.href = href
        self.fragment = fragment
        self.depth = depth
    }
}

/// Parsers for the two table-of-contents documents an EPUB can carry: the
/// EPUB3 navigation document (`nav.xhtml`) and the EPUB2 NCX (`toc.ncx`).
///
/// This is a PORT of the Linux app's parser (`sn-doc/src/epub.rs`), and the
/// port keeps its decisions because they are the ones a real textbook
/// needs:
///
/// * **The NCX is parsed with a STACK, one frame per `<navPoint>`.** A
///   container's `<navPoint>` closes AFTER its children's — that is what
///   "nested" means in an NCX — so a parser that publishes a row when the
///   navPoint closes emits the children FIRST and the container LAST (or,
///   worse, drops the container's row entirely, which is what the Linux app
///   used to do). Nelson's Textbook of Pediatrics is 3006 navPoints, 310 of
///   them containers; the old parser published 2696 rows, none of them a
///   Volume, a Part or a Chapter, and the contents was "a flat wall of
///   sections with no hierarchy above them" (user report). The parser here
///   RESERVES a slot when a navPoint opens and FILLS it when the navPoint
///   closes, so the rows come out in the document's order — parent before
///   children — and every container keeps its own row.
///
/// * **The href's fragment is kept**, and the row's document is matched to
///   the spine by exact path first and by FILE NAME second (a contents row
///   says `chapter.xhtml`, the spine says `OEBPS/text/chapter.xhtml`).
///
/// Pure XML → rows, no zip and no file system: the parser is testable on
/// its own, and the archive plumbing stays in `EpubInfo`.
public enum EpubTocParser {

    // MARK: - NCX (EPUB2)

    /// The rows of an EPUB2 NCX, in the document's order.
    ///
    /// `baseDir` is the NCX file's own directory: its hrefs are relative to
    /// it (usually the OPF's directory, but never assume).
    public static func ncx(_ data: Data, baseDir: String) -> [EpubTocRow] {
        let delegate = NcxDelegate(baseDir: baseDir)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return delegate.rows
    }

    // MARK: - Navigation document (EPUB3)

    /// The rows of an EPUB3 navigation document.
    ///
    /// The document may carry several `<nav>` lists (the contents, the
    /// landmarks, the page list). The one marked `epub:type="toc"` wins —
    /// EPUB 3.3 dropped the prefix and uses a plain `type="toc"`, so both
    /// are read. A document with no marked nav falls back to its first nav
    /// that has rows: a nav document is still better than no contents.
    public static func nav(_ data: Data, baseDir: String) -> [EpubTocRow] {
        let delegate = NavDelegate(baseDir: baseDir)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return delegate.rows
    }

    /// The richer of two contents: the one that carries a hierarchy.
    ///
    /// A book can ship an EPUB3 nav document whose rows are all top-level
    /// (a flat list of sections) NEXT TO an NCX that nests properly. The
    /// flat nav is not wrong, but it throws the book away — and the reader's
    /// tree is built from the depth. So: when one side nests and the other
    /// does not, the nesting side wins. When both are flat (or both nest),
    /// the first (the EPUB3 nav) wins, as the spec's order says.
    public static func richer(_ preferred: [EpubTocRow], _ other: [EpubTocRow]) -> [EpubTocRow] {
        if preferred.isEmpty { return other }
        if other.isEmpty { return preferred }
        let preferredDepth = preferred.map(\.depth).max() ?? 0
        let otherDepth = other.map(\.depth).max() ?? 0
        return otherDepth > preferredDepth ? other : preferred
    }

    // MARK: - Path helpers

    /// The `#anchor` suffix of an href, `nil` when it carries none.
    public static func fragment(of href: String) -> String? {
        guard let hash = href.firstIndex(of: "#") else { return nil }
        let fragment = String(href[href.index(after: hash)...])
        return fragment.isEmpty ? nil : fragment
    }

    /// The href without its `#anchor`.
    public static func stripFragment(_ href: String) -> String {
        guard let hash = href.firstIndex(of: "#") else { return href }
        return String(href[href.startIndex..<hash])
    }

    /// Percent-decoding, with the `+` left alone (a `+` in a path is a
    /// `+`, not a space — that rule belongs to form encoding).
    public static func percentDecode(_ string: String) -> String {
        string.removingPercentEncoding ?? string
    }

    /// Resolves an href against a base directory: the fragment is split
    /// off, `.` and `..` are collapsed, and the result is the zip entry
    /// path. PURELY lexical — a relative `URL(fileURLWithPath:)` would
    /// anchor to the process CWD and leak it into every resolved path.
    public static func resolve(_ href: String, relativeTo baseDir: String) -> String {
        let clean = stripFragment(href)
        guard !clean.isEmpty else { return clean }
        var stack = baseDir.split(separator: "/")
        for part in clean.split(separator: "/") {
            switch part {
            case ".", "": continue
            case "..":
                if !stack.isEmpty { stack.removeLast() }
            default:
                stack.append(part)
            }
        }
        return stack.joined(separator: "/")
    }

    /// The document and the anchor an href names.
    ///
    /// The href is percent-DECODED FIRST (a zip entry name is raw, an
    /// href is not), then the fragment is split off, then the document is
    /// resolved against the TOC file's own directory.
    public static func target(of href: String, relativeTo baseDir: String) -> (path: String, fragment: String?) {
        let decoded = percentDecode(href)
        return (
            path: resolve(stripFragment(decoded), relativeTo: baseDir),
            fragment: fragment(of: decoded)
        )
    }

    /// The spine index of the document a row names.
    ///
    /// Exact path first, FILE NAME second: a contents row says
    /// `chapter.xhtml`, the spine says `OEBPS/text/chapter.xhtml`, and a
    /// suffix match of the whole path never matched — so every row had to
    /// be hunted down by hand.
    public static func spineIndex(of href: String, in spine: [String]) -> Int? {
        if let exact = spine.firstIndex(of: href) { return exact }
        let base = (href as NSString).lastPathComponent
        guard !base.isEmpty else { return nil }
        return spine.firstIndex { ($0 as NSString).lastPathComponent == base }
    }

    // MARK: - The NCX delegate

    /// The NCX parser: one frame per `<navPoint>`, and a slot reserved
    /// when the navPoint opens so the rows come out in document order.
    private final class NcxDelegate: NSObject, XMLParserDelegate {
        /// One `<navPoint>`'s own label, href, depth and reserved slot.
        private struct Frame {
            var label: String = ""
            var href: String?
            let depth: Int
            let slot: Int
        }

        private let baseDir: String
        /// The rows, in the document's order. A slot is reserved when a
        /// navPoint opens and filled when it closes; a navPoint with no
        /// `<content>` — no page to point at — leaves its slot empty and
        /// the row never appears.
        private var slots: [EpubTocRow?] = []
        private var stack: [Frame] = []
        private var collectingLabel = false
        private var inNavMap = false

        init(baseDir: String) {
            self.baseDir = baseDir
        }

        var rows: [EpubTocRow] {
            slots.compactMap { $0 }
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            switch EpubTocParser.localName(qName ?? elementName) {
            case "navMap":
                inNavMap = true
            case "navPoint" where inNavMap:
                // The slot is reserved NOW — the row is filled when this
                // navPoint closes, but its PLACE in the contents is decided
                // by the order the navPoints OPEN.
                slots.append(nil)
                stack.append(Frame(depth: stack.count, slot: slots.count - 1))
                collectingLabel = false
            case "text" where !stack.isEmpty:
                collectingLabel = true
            case "content":
                if let src = attributeDict["src"], !stack.isEmpty {
                    stack[stack.count - 1].href = src
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard collectingLabel, !stack.isEmpty else { return }
            stack[stack.count - 1].label += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            switch EpubTocParser.localName(qName ?? elementName) {
            case "text":
                collectingLabel = false
            case "navPoint" where inNavMap:
                guard let frame = stack.popLast() else { return }
                publish(frame)
            default:
                break
            }
        }

        /// Fills the frame's slot with its row.
        private func publish(_ frame: Frame) {
            guard let href = frame.href, !href.isEmpty else { return }
            let target = EpubTocParser.target(of: href, relativeTo: baseDir)
            let label = frame.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return }
            slots[frame.slot] = EpubTocRow(
                label: label,
                href: target.path,
                fragment: target.fragment,
                depth: frame.depth
            )
        }
    }

    // MARK: - The nav delegate

    /// The EPUB3 navigation document parser: the anchors of the nav marked
    /// `toc`, nested by the `<ol>` they sit in.
    private final class NavDelegate: NSObject, XMLParserDelegate {
        private let baseDir: String
        /// One array of rows per `<nav>` in the document.
        private var navs: [[EpubTocRow]] = []
        /// Which navs were marked as the contents.
        private var tocNavs: Set<Int> = []
        private var olDepth = 0
        private var anchorHref: String?
        private var anchorLabel = ""

        init(baseDir: String) {
            self.baseDir = baseDir
        }

        var rows: [EpubTocRow] {
            // The marked nav wins; a document with no marked nav falls back
            // to its first nav that actually has rows.
            for index in tocNavs.sorted() where index < navs.count && !navs[index].isEmpty {
                return navs[index]
            }
            return navs.first(where: { !$0.isEmpty }) ?? []
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = EpubTocParser.localName(qName ?? elementName)
            switch name {
            case "nav":
                navs.append([])
                let type = attributeDict["epub:type"] ?? attributeDict["type"] ?? ""
                if type.split(separator: " ").contains("toc") {
                    tocNavs.insert(navs.count - 1)
                }
                olDepth = 0
            case "ol":
                olDepth += 1
            case "a":
                anchorHref = attributeDict["href"]
                anchorLabel = ""
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard anchorHref != nil else { return }
            anchorLabel += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            switch EpubTocParser.localName(qName ?? elementName) {
            case "a":
                defer {
                    anchorHref = nil
                    anchorLabel = ""
                }
                guard let href = anchorHref, !href.isEmpty, !navs.isEmpty else { return }
                let label = anchorLabel
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    // Collapses the whitespace runs a multi-line label
                    // accumulates.
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                guard !label.isEmpty else { return }
                let target = EpubTocParser.target(of: href, relativeTo: baseDir)
                navs[navs.count - 1].append(EpubTocRow(
                    label: label,
                    href: target.path,
                    fragment: target.fragment,
                    // The `<ol>` the anchor sits in is still open when the
                    // anchor closes — one level of nesting per list.
                    depth: max(0, olDepth - 1)
                ))
            case "ol":
                olDepth = max(0, olDepth - 1)
            default:
                break
            }
        }
    }

    // MARK: - XML name helpers

    /// "dc:title" → "title", "title" → "title". XMLParser hands prefixed
    /// qNames for namespaced elements; the targets are matched on the local
    /// part so prefix variations keep working.
    static func localName(_ qName: String) -> String {
        qName.split(separator: ":", maxSplits: 1).last.map(String.init) ?? qName
    }
}
