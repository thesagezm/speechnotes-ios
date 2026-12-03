import Foundation

/// One table-of-contents row, already resolved to a ZIP entry path
/// (fragment `#…` stripped).
public struct EpubTocEntry: Equatable {
    public let label: String
    public let href: String
    /// The `#anchor` the row's href carried, if any — what the reader
    /// scrolls to INSIDE the chapter. Without it a row that names a
    /// section can only open the chapter's first page.
    public let fragment: String?
    /// Index into the spine of the document this row points at, when the
    /// row names one. Resolved at PARSE time (exact path first, file name
    /// second), so the reader jumps without a lookup of its own.
    public let spineIndex: Int?
    /// Nesting level from the TOC document (navPoint/ol nesting; 0 = top).
    /// The reader renders the TOC as a drop-down tree from it.
    public let depth: Int

    public init(
        label: String,
        href: String,
        fragment: String? = nil,
        spineIndex: Int? = nil,
        depth: Int
    ) {
        self.label = label
        self.href = href
        self.fragment = fragment
        self.spineIndex = spineIndex
        self.depth = depth
    }
}

/// What the library list + reader need to know about an EPUB without ever
/// rendering it: metadata, spine (reading order), TOC and cover location.
/// Parsed with Foundation's XMLParser only — no dependencies. Rendering is
/// epub.js's job; this type exists so the LIBRARY never opens a webview
/// (title/author/cover for a shelf of books must cost a few XML reads, not
/// one web process per book).
public struct EpubInfo: Equatable {
    public let title: String?
    public let creator: String?
    public let language: String?
    /// Zip entry paths of the spine items, in reading order.
    public let spine: [String]
    public let toc: [EpubTocEntry]
    /// Zip entry path of the cover image (EPUB3 `properties="cover-image"`
    /// or EPUB2 `<meta name="cover">` — Gutenberg uses the latter), if found.
    public let coverPath: String?
}

/// Parsing entry point + XML delegates. (`EpubInfo` above is the parsed
/// RESULT type; this enum is the operations namespace.)
public enum EpubParser {

    public enum EpubError: Error, Equatable {
        /// META-INF/container.xml missing or has no rootfile.
        case missingContainer
        /// The OPF file named by container.xml is missing.
        case missingOpf(path: String)
        /// The OPF could not be parsed as XML (EPUB requires well-formed XML;
        /// this indicates a broken container, not a style variant).
        case malformedOpf(path: String, message: String)
    }

    /// Parses metadata from a whole EPUB archive. Only reads a handful of
    /// small XML entries — pass the file memory-mapped if it is large.
    public static func parse(archive: Data) throws -> EpubInfo {
        let containerData: Data
        do {
            containerData = try ZipReader.readEntry("META-INF/container.xml", in: archive)
        } catch ZipReader.ZipError.entryNotFound, ZipReader.ZipError.notAZipFile {
            throw EpubError.missingContainer
        }
        let opfPath = ContainerDelegate.run(containerData)
        guard let opfPath else { throw EpubError.missingContainer }
        guard let opfData = try? ZipReader.readEntry(opfPath, in: archive) else {
            throw EpubError.missingOpf(path: opfPath)
        }

        let opf = PackageDelegate.run(opfData)
        guard opf.parsedWithoutError else {
            throw EpubError.malformedOpf(path: opfPath, message: opf.errorMessage ?? "unknown")
        }

        let opfDir = directory(of: opfPath)
        let manifestByID = opf.manifest
        var spine = opf.spineItemRefs.compactMap { id -> String? in
            guard let href = manifestByID[id]?.href else { return nil }
            return resolve(href, relativeTo: opfDir)
        }
        // An EPUB3 without a spine: every document item, in MANIFEST order.
        // The manifest order is the author's reading order, and a book
        // without a spine is still a book — the reader must be able to
        // walk it. (The Linux app's rule, ported.)
        if spine.isEmpty {
            spine = opf.manifestOrder.compactMap { item -> String? in
                let isDocument = item.properties.isEmpty
                    || item.properties.contains("svg")
                guard isDocument else { return nil }
                let lower = item.href.lowercased()
                guard lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm") else { return nil }
                return resolve(item.href, relativeTo: opfDir)
            }
        }

        // Cover: EPUB3 property first (explicit), EPUB2 meta fallback
        // (Gutenberg's convention — verified against pg1342/pg11).
        var coverPath: String? = nil
        if let item = opf.manifest.values.first(where: { $0.properties.contains("cover-image") }) {
            coverPath = resolve(item.href, relativeTo: opfDir)
        } else if let coverID = opf.coverMetaID, let item = manifestByID[coverID] {
            coverPath = resolve(item.href, relativeTo: opfDir)
        }

        let toc = toc(from: opf, archive: archive, opfDir: opfDir, spine: spine)
        return EpubInfo(
            title: opf.title,
            creator: opf.creator,
            language: opf.language,
            spine: spine,
            toc: toc,
            coverPath: coverPath
        )
    }

    // MARK: - TOC

    /// EPUB3 `properties="nav"` XHTML preferred, EPUB2 NCX fallback (the
    /// spine's `toc=` attribute, else the NCX media-type in the manifest).
    /// TOC problems are never fatal — a shelf book without a TOC is still
    /// readable; navigation just falls back to the spine.
    ///
    /// The two documents are parsed SEPARATELY and the richer one wins: a
    /// book can ship a flat EPUB3 nav next to a properly nested NCX (the
    /// Nelson shape), and the flat nav would throw the book's hierarchy
    /// away. The rows then carry their `#anchor` and the spine index of
    /// the document they name, so the reader jumps straight to the
    /// section instead of hunting for it.
    private static func toc(
        from opf: PackageDelegate.Package,
        archive: Data,
        opfDir: String,
        spine: [String]
    ) -> [EpubTocEntry] {
        var navRows: [EpubTocRow] = []
        if let navItem = opf.manifest.values.first(where: { $0.properties.contains("nav") }) {
            let navPath = resolve(navItem.href, relativeTo: opfDir)
            if let navData = try? ZipReader.readEntry(navPath, in: archive) {
                // Nav anchors are relative to the NAV file's directory
                // (usually the same as the OPF's, but never assume).
                navRows = EpubTocParser.nav(navData, baseDir: directory(of: navPath))
            }
        }

        var ncxRows: [EpubTocRow] = []
        let ncxHref: String? = opf.spineTocID.flatMap { opf.manifest[$0]?.href }
            ?? opf.manifest.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" })?.href
        if let ncxHref {
            let ncxPath = resolve(ncxHref, relativeTo: opfDir)
            if let ncxData = try? ZipReader.readEntry(ncxPath, in: archive) {
                ncxRows = EpubTocParser.ncx(ncxData, baseDir: directory(of: ncxPath))
            }
        }

        return EpubTocParser.richer(navRows, ncxRows).map { row in
            EpubTocEntry(
                label: row.label,
                href: row.href,
                fragment: row.fragment,
                spineIndex: spineIndex(of: row.href, in: spine),
                depth: row.depth
            )
        }
    }

    /// The spine index of the document a row names.
    ///
    /// Exact path first, FILE NAME second: a contents row says
    /// `chapter.xhtml`, the spine says `OEBPS/text/chapter.xhtml`, and a
    /// suffix match of the whole path is what the reader used to do —
    /// which never matched, so every row had to be hunted down by hand.
    static func spineIndex(of href: String, in spine: [String]) -> Int? {
        EpubTocParser.spineIndex(of: href, in: spine)
    }

    // MARK: - Path helpers

    /// Directory part of a zip entry path ("OEBPS/content.opf" → "OEBPS",
    /// "content.opf" → "").
    static func directory(of path: String) -> String {
        guard let idx = path.lastIndex(of: "/") else { return "" }
        return String(path[path.startIndex..<idx])
    }

    /// Resolves an OPF/NCX href to a zip entry path: fragment stripped,
    /// `.` and `..` collapsed, then percent-decoded (zip entry names are raw
    /// while spec-compliant OPFs encode spaces etc.). PURELY lexical — a
    /// relative `URL(fileURLWithPath:)` would anchor to the process CWD and
    /// silently leak it into every resolved path (CI-caught exactly that).
    static func resolve(_ href: String, relativeTo baseDir: String) -> String {
        let joined = EpubTocParser.resolve(href, relativeTo: baseDir)
        return joined.removingPercentEncoding ?? joined
    }

    // MARK: - container.xml

    private final class ContainerDelegate: NSObject, XMLParserDelegate {
        static func run(_ data: Data) -> String? {
            let delegate = ContainerDelegate()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            parser.parse()
            return delegate.rootfilePath
        }

        var rootfilePath: String?

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if localName(qName ?? elementName) == "rootfile" {
                rootfilePath = rootfilePath ?? attributeDict["full-path"]
            }
        }
    }

    // MARK: - OPF (package)

    private final class PackageDelegate: NSObject, XMLParserDelegate {
        struct Item {
            var href: String
            var mediaType: String
            var properties: [String]
        }

        struct Package {
            var title: String?
            var creator: String?
            var language: String?
            var coverMetaID: String?
            var manifest: [String: Item] = [:]
            /// The manifest items in the order the OPF lists them — the
            /// fallback reading order of an EPUB3 without a spine.
            var manifestOrder: [Item] = []
            var spineItemRefs: [String] = []
            var spineTocID: String?
            var parsedWithoutError = true
            var errorMessage: String?
        }

        static func run(_ data: Data) -> Package {
            let delegate = PackageDelegate()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            parser.shouldResolveExternalEntities = false
            parser.parse()
            return delegate.pkg
        }

        var pkg = Package()
        private var textBuffer = ""
        private var capturing: String?

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = localName(qName ?? elementName)
            let isDublinCore = namespaceURI == "http://purl.org/dc/elements/1.1/" || (qName ?? elementName).hasPrefix("dc:")
            if isDublinCore, name == "title" || name == "creator" || name == "language" {
                textBuffer = ""
                capturing = name
            } else if name == "meta" {
                if attributeDict["name"] == "cover" {
                    pkg.coverMetaID = pkg.coverMetaID ?? attributeDict["content"]
                }
            } else if name == "item" {
                if let id = attributeDict["id"], let href = attributeDict["href"] {
                    let item = Item(
                        href: href,
                        mediaType: attributeDict["media-type"] ?? "",
                        properties: (attributeDict["properties"] ?? "")
                            .split(separator: " ")
                            .map(String.init)
                    )
                    pkg.manifest[id] = item
                    pkg.manifestOrder.append(item)
                }
            } else if name == "itemref" {
                if let idref = attributeDict["idref"] {
                    pkg.spineItemRefs.append(idref)
                }
            } else if name == "spine" {
                pkg.spineTocID = attributeDict["toc"]
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            textBuffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = localName(qName ?? elementName)
            if capturing == name {
                let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    switch name {
                    case "title": pkg.title = pkg.title ?? value
                    case "creator": pkg.creator = pkg.creator ?? value
                    case "language": pkg.language = pkg.language ?? value
                    default: break
                    }
                }
                capturing = nil
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            pkg.parsedWithoutError = false
            pkg.errorMessage = parseError.localizedDescription
        }
    }

    // MARK: - XML name helpers

    /// "dc:title" → "title", "title" → "title". XMLParser hands prefixed
    /// qNames for namespaced elements; the app targets are matched on the
    /// local part so prefix variations keep working.
    private static func localName(_ qName: String) -> String {
        qName.split(separator: ":", maxSplits: 1).last.map(String.init) ?? qName
    }
}
