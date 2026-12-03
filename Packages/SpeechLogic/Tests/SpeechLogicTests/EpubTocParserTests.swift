import XCTest
@testable import SpeechLogic

/// The table-of-contents parser's tests.
///
/// The fixture is NELSON-SHAPED on purpose: a textbook's contents is a
/// tree of CONTAINERS (a Volume, a Part, a Chapter) whose own rows point
/// at a page, each with leaves (the sections) under it. The old parser
/// published the leaves only — and in the wrong order — so the reader's
/// contents was "a flat wall of sections with no hierarchy above them"
/// (the Nelson report: 3006 navPoints, 310 of them containers, 2696 rows
/// published).
final class EpubTocParserTests: XCTestCase {

    // MARK: - The NCX (EPUB2)

    /// A textbook's NCX: four levels, containers before their children,
    /// and an anchor on a leaf.
    private let nelsonNCX = """
    <?xml version="1.0" encoding="UTF-8"?>
    <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
      <head><meta name="dtb:uid" content="nelson"/></head>
      <docTitle><text>Nelson's Textbook of Pediatrics</text></docTitle>
      <navMap>
        <navPoint id="vol1" playOrder="1">
          <navLabel><text>Volume 1</text></navLabel>
          <content src="text/vol1.xhtml"/>
          <navPoint id="part1" playOrder="2">
            <navLabel><text>Part One: General Pediatrics</text></navLabel>
            <content src="text/part1.xhtml"/>
            <navPoint id="ch1" playOrder="3">
              <navLabel><text>Chapter 1: Growth and Development</text></navLabel>
              <content src="text/ch1.xhtml"/>
              <navPoint id="sec1" playOrder="4">
                <navLabel><text>Normal Growth</text></navLabel>
                <content src="text/ch1.xhtml#normal-growth"/>
              </navPoint>
              <navPoint id="sec2" playOrder="5">
                <navLabel><text>Abnormal Growth</text></navLabel>
                <content src="text/ch1.xhtml#abnormal-growth"/>
              </navPoint>
            </navPoint>
          </navPoint>
        </navPoint>
        <navPoint id="vol2" playOrder="6">
          <navLabel><text>Volume 2</text></navLabel>
          <content src="text/vol2.xhtml"/>
        </navPoint>
      </navMap>
    </ncx>
    """

    func testEveryNavPointKeepsItsOwnRow() {
        let rows = EpubTocParser.ncx(Data(nelsonNCX.utf8), baseDir: "OEBPS")
        // Six navPoints in the fixture — six rows. The old parser published
        // only the leaves here, and in the wrong order.
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows.map(\.label), [
            "Volume 1",
            "Part One: General Pediatrics",
            "Chapter 1: Growth and Development",
            "Normal Growth",
            "Abnormal Growth",
            "Volume 2",
        ])
    }

    func testTheRowsComeOutInDocumentOrderParentsFirst() {
        let rows = EpubTocParser.ncx(Data(nelsonNCX.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.map(\.label), [
            "Volume 1",
            "Part One: General Pediatrics",
            "Chapter 1: Growth and Development",
            "Normal Growth",
            "Abnormal Growth",
            "Volume 2",
        ])
    }

    func testTheDepthIsTheNavPointNesting() {
        let rows = EpubTocParser.ncx(Data(nelsonNCX.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 3, 3, 0])
    }

    func testTheHrefsResolveAgainstTheNcxDirectory() {
        let rows = EpubTocParser.ncx(Data(nelsonNCX.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.first?.href, "OEBPS/text/vol1.xhtml")
        XCTAssertEqual(rows.last?.href, "OEBPS/text/vol2.xhtml")
    }

    func testTheAnchorSurvivesTheParse() {
        let rows = EpubTocParser.ncx(Data(nelsonNCX.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows[3].fragment, "normal-growth")
        XCTAssertEqual(rows[4].fragment, "abnormal-growth")
        // The container rows name a document, not an anchor.
        XCTAssertNil(rows[0].fragment)
        // The anchor is NOT part of the path.
        XCTAssertEqual(rows[3].href, "OEBPS/text/ch1.xhtml")
    }

    func testAContainerWithoutAPageIsSkippedButItsChildrenSurvive() {
        let ncx = """
        <ncx><navMap>
          <navPoint id="p1">
            <navLabel><text>Part</text></navLabel>
            <navPoint id="c1">
              <navLabel><text>Chapter</text></navLabel>
              <content src="text/ch1.xhtml"/>
            </navPoint>
          </navPoint>
        </navMap></ncx>
        """
        let rows = EpubTocParser.ncx(Data(ncx.utf8), baseDir: "OEBPS")
        // The container names no page — there is nowhere for its row to go
        // — but its CHILD keeps its own row and its own depth.
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].label, "Chapter")
        XCTAssertEqual(rows[0].depth, 1)
    }

    func testPercentEncodedHrefsAreDecoded() {
        let ncx = """
        <ncx><navMap>
          <navPoint id="p1">
            <navLabel><text>Chapter One</text></navLabel>
            <content src="text/chapter%20one.xhtml"/>
          </navPoint>
        </navMap></ncx>
        """
        let rows = EpubTocParser.ncx(Data(ncx.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.first?.href, "OEBPS/text/chapter one.xhtml")
    }

    // MARK: - The navigation document (EPUB3)

    func testTheNavMarkedAsTheContentsWins() {
        let nav = """
        <html><body>
          <nav epub:type="landmarks"><ol><li><a href="cover.xhtml">Cover</a></li></ol></nav>
          <nav epub:type="toc"><ol>
            <li><a href="ch1.xhtml">Chapter One</a>
              <ol><li><a href="ch1.xhtml#part">A section</a></li></ol>
            </li>
            <li><a href="ch2.xhtml">Chapter Two</a></li>
          </ol></nav>
        </body></html>
        """
        let rows = EpubTocParser.nav(Data(nav.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.map(\.label), ["Chapter One", "A section", "Chapter Two"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 0])
        XCTAssertEqual(rows[1].fragment, "part")
    }

    func testEpub33sPlainTypeAttributeIsTheContentsToo() {
        let nav = """
        <html><body>
          <nav type="page-list"><ol><li><a href="p1.xhtml">Page 1</a></li></ol></nav>
          <nav type="toc"><ol><li><a href="ch1.xhtml">Chapter One</a></li></ol></nav>
        </body></html>
        """
        let rows = EpubTocParser.nav(Data(nav.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.map(\.label), ["Chapter One"])
    }

    func testANavWithNoMarkedContentsFallsBackToItsFirstNav() {
        let nav = """
        <html><body>
          <nav><ol><li><a href="ch1.xhtml">Chapter One</a></li></ol></nav>
        </body></html>
        """
        let rows = EpubTocParser.nav(Data(nav.utf8), baseDir: "OEBPS")
        XCTAssertEqual(rows.map(\.label), ["Chapter One"])
    }

    // MARK: - Choosing between the two documents

    func testTheNestingDocumentWinsOverTheFlatOne() {
        let flat = [EpubTocRow(label: "Section", href: "a.xhtml", depth: 0)]
        let nested = [
            EpubTocRow(label: "Volume", href: "v.xhtml", depth: 0),
            EpubTocRow(label: "Chapter", href: "c.xhtml", depth: 1),
        ]
        // The Nelson shape: a flat EPUB3 nav beside a properly nested NCX.
        XCTAssertEqual(EpubTocParser.richer(flat, nested).map(\.label), ["Volume", "Chapter"])
        XCTAssertEqual(EpubTocParser.richer(nested, flat).map(\.label), ["Volume", "Chapter"])
    }

    func testTheFirstDocumentWinsWhenBothAreFlat() {
        let nav = [EpubTocRow(label: "From the nav", href: "a.xhtml", depth: 0)]
        let ncx = [EpubTocRow(label: "From the ncx", href: "b.xhtml", depth: 0)]
        XCTAssertEqual(EpubTocParser.richer(nav, ncx).map(\.label), ["From the nav"])
    }

    func testAnEmptyDocumentLosesToTheOtherOne() {
        let rows = [EpubTocRow(label: "Row", href: "a.xhtml", depth: 0)]
        XCTAssertEqual(EpubTocParser.richer([], rows).count, 1)
        XCTAssertEqual(EpubTocParser.richer(rows, []).count, 1)
    }

    // MARK: - The spine mapping

    func testARowMapsToItsSpineItemByPath() {
        let spine = ["OEBPS/text/vol1.xhtml", "OEBPS/text/ch1.xhtml"]
        XCTAssertEqual(EpubTocParser.spineIndex(of: "OEBPS/text/ch1.xhtml", in: spine), 1)
    }

    func testARowMapsToItsSpineItemByFileNameWhenThePathDiffers() {
        // The contents says "ch1.xhtml"; the spine says
        // "OEBPS/text/ch1.xhtml". A whole-path suffix match never matched
        // this, which is why rows did nothing.
        let spine = ["OEBPS/text/vol1.xhtml", "OEBPS/text/ch1.xhtml"]
        XCTAssertEqual(EpubTocParser.spineIndex(of: "ch1.xhtml", in: spine), 1)
    }

    func testARowThatNamesNoSpineItemHasNoIndex() {
        let spine = ["OEBPS/text/ch1.xhtml"]
        XCTAssertNil(EpubTocParser.spineIndex(of: "OEBPS/text/other.xhtml", in: spine))
    }

    // MARK: - Path helpers

    func testTheFragmentIsSplitOffTheHref() {
        XCTAssertEqual(EpubTocParser.fragment(of: "ch1.xhtml#anchor"), "anchor")
        XCTAssertNil(EpubTocParser.fragment(of: "ch1.xhtml"))
        XCTAssertNil(EpubTocParser.fragment(of: "ch1.xhtml#"))
        XCTAssertEqual(EpubTocParser.stripFragment("ch1.xhtml#anchor"), "ch1.xhtml")
    }

    func testThePathIsResolvedLexically() {
        XCTAssertEqual(EpubTocParser.resolve("chap1.xhtml", relativeTo: "OEBPS"), "OEBPS/chap1.xhtml")
        XCTAssertEqual(EpubTocParser.resolve("../styles/main.css", relativeTo: "OEBPS/text"), "OEBPS/styles/main.css")
    }
}
