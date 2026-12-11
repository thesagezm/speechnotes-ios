import XCTest
@testable import SpeechLogic

/// SelectionOffsetMapper: the bridge between "the reader selected this" and
/// "the engine starts reading here". The surfaces and the engine never read
/// the same bytes, so the mapper's whole job is to survive the difference
/// (whitespace) and refuse everything else.
final class SelectionOffsetMapperTests: XCTestCase {

    // MARK: - The happy path

    func testExactBlockMapsToItsOwnOffset() {
        // "The first sentence. " is 20 UTF-16 units, so the second sentence
        // starts at 20.
        let speech = "The first sentence. The second sentence. The third sentence."
        let block = "The second sentence."
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 0, speechText: speech),
            20
        )
    }

    func testIntraBlockOffsetIsAdded() {
        // "Alpha " is 6 units; "beta " starts at 6, so "gamma" starts at 11.
        let speech = "Alpha beta gamma delta."
        let block = "beta gamma"
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 5, speechText: speech),
            11
        )
    }

    func testOffsetAtTheEndOfTheBlockResolves() {
        // "Alpha beta" ends at 10 — the space before "gamma" in the speech
        // text.
        let speech = "Alpha beta gamma."
        let block = "Alpha beta"
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: block.utf16.count, speechText: speech),
            10
        )
    }

    // MARK: - Whitespace differences (the reason this module exists)

    func testNewlinesInTheBlockMatchSpacesInTheSpeechText() {
        let speech = "One two three four five."
        let block = "two\nthree\nfour"
        // The speech text holds "two three four" starting after "One ".
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 0, speechText: speech),
            4
        )
    }

    func testCollapsedWhitespaceRunDoesNotShiftLaterOffsets() {
        let speech = "One two three."
        let block = "One   two"
        // The block's "w" (offset 7 — the run occupies 3, 4 and 5) is the
        // speech text's "w" at 5: the collapsed run must not move it.
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 7, speechText: speech),
            5
        )
    }

    func testLeadingAndTrailingWhitespaceIsIgnored() {
        let speech = "The body of the article."
        let block = "\n\n  The body of the article.  \n"
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 0, speechText: speech),
            0
        )
    }

    func testNonBreakingSpaceIsTreatedAsWhitespace() {
        let speech = "one two three"
        let block = "one\u{00A0}two"
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 0, speechText: speech),
            0
        )
    }

    // MARK: - Refusals

    func testUnknownBlockIsNil() {
        XCTAssertNil(
            SelectionOffsetMapper.speechOffset(
                blockText: "a sentence the engine never said",
                blockOffset: 0,
                speechText: "The engine said something else entirely."
            )
        )
    }

    func testOutOfRangeBlockOffsetIsNil() {
        XCTAssertNil(
            SelectionOffsetMapper.speechOffset(
                blockText: "short",
                blockOffset: 99,
                speechText: "short text"
            )
        )
    }

    func testNegativeBlockOffsetIsNil() {
        XCTAssertNil(
            SelectionOffsetMapper.speechOffset(
                blockText: "short",
                blockOffset: -1,
                speechText: "short text"
            )
        )
    }

    func testEmptyInputsAreNil() {
        XCTAssertNil(SelectionOffsetMapper.speechOffset(blockText: "", blockOffset: 0, speechText: "text"))
        XCTAssertNil(SelectionOffsetMapper.speechOffset(blockText: "text", blockOffset: 0, speechText: ""))
    }

    // MARK: - The selected-text fallback

    func testSelectedTextFallbackFindsThePassage() {
        let speech = "The quick brown fox jumps over the lazy dog."
        let selected = "brown fox"
        // "The quick " is 10 units.
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(selectedText: selected, speechText: speech),
            10
        )
    }

    func testSelectedTextFallbackIsNilWhenAbsent() {
        XCTAssertNil(
            SelectionOffsetMapper.speechOffset(
                selectedText: "not in here",
                speechText: "something else"
            )
        )
    }

    func testSelectedTextFallbackSurvivesWhitespaceDifferences() {
        let speech = "The quick brown fox"
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(selectedText: "quick\nbrown", speechText: speech),
            4
        )
    }

    // MARK: - PDF selections

    /// A chapter of pages: the speech text joins them with a paragraph
    /// break, and the sidecar says where each one starts.
    private func pdfChapter(_ pages: [String]) -> (speech: String, offsets: [PdfPageOffset]) {
        var speech = ""
        var offsets: [PdfPageOffset] = []
        for (index, page) in pages.enumerated() {
            // A page with no text gets no entry — the extraction's rule.
            guard !page.isEmpty else { continue }
            if !speech.isEmpty { speech += "\n\n" }
            offsets.append(PdfPageOffset(page: index, utf16Offset: speech.utf16.count))
            speech += page
        }
        return (speech, offsets)
    }

    private func pdfOffset(
        _ selected: String,
        at location: Int?,
        onPage page: String,
        pageIndex: Int = 1,
        readingOrder: Double? = nil,
        offsets: [PdfPageOffset],
        speech: String
    ) -> Int? {
        SelectionOffsetMapper.speechOffset(
            pdfSelection: SelectionOffsetMapper.PdfTextSelection(
                text: selected,
                pageText: page,
                pageIndex: pageIndex,
                location: location,
                readingOrderFraction: readingOrder
            ),
            pageOffsets: offsets,
            speechText: speech
        )
    }

    func testPDFSelectionMapsThroughItsOwnLine() {
        let page = "Intro line.\nThe quick brown fox jumps.\nOutro line."
        let (speech, offsets) = pdfChapter(["Front matter.", page])
        let pageStart = offsets[1].utf16Offset
        // "Intro line.\nThe quick " precedes the selection on its page.
        let location = "Intro line.\nThe quick ".utf16.count
        XCTAssertEqual(
            pdfOffset("brown fox", at: location, onPage: page, offsets: offsets, speech: speech),
            pageStart + location
        )
    }

    func testPDFSelectionAtTheStartOfItsLineIsFoundOnItsOwn() {
        let page = "One cat.\nTwo dogs.\nThree birds."
        let (speech, offsets) = pdfChapter(["Front matter.", page])
        // Nothing precedes the selection on its line, so there is no line
        // context to match — the selection is found by itself.
        XCTAssertEqual(
            pdfOffset("Two dogs", at: "One cat.\n".utf16.count, onPage: page, offsets: offsets, speech: speech),
            offsets[1].utf16Offset + "One cat.\n".utf16.count
        )
    }

    func testPDFSelectionOnATwoColumnPageIsFoundInTheColumnOrder() {
        // PDFKit reads the page line by line across the gutter; the speech
        // text reads the left column, then the right.
        let page = "L1 R1\nL2 R2\nL3 R3"
        let spoken = "L1 L2 L3\n\nR1 R2 R3"
        let (speech, offsets) = pdfChapter([spoken])
        // "L2 " precedes the selection on its line, but not in the speech
        // text, so the line match fails and the selection stands alone.
        XCTAssertEqual(
            pdfOffset("R2", at: "L1 R1\nL2 ".utf16.count, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            "L1 L2 L3\n\nR1 ".utf16.count
        )
    }

    func testPDFSelectionThatRepeatsTakesTheOccurrenceNearestPDFKit() {
        let page = "L1 R1\nL2 R2\nL3 R1"
        let spoken = "L1 L2 L3\n\nR1 R2 R1"
        let (speech, offsets) = pdfChapter([spoken])
        let first = "L1 R1\nL2 R2\nL3 ".utf16.count
        XCTAssertEqual(
            pdfOffset("R1", at: first, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            "L1 L2 L3\n\nR1 R2 ".utf16.count
        )
        let second = "L1 ".utf16.count
        XCTAssertEqual(
            pdfOffset("R1", at: second, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            "L1 L2 L3\n\n".utf16.count
        )
    }

    func testPDFSelectionUsesTheReadingOrderWhenThereIsNoLocation() {
        // The same two-column page as above: "R1" occurs TWICE in the
        // speech text. With no location to go by, the reading order is the
        // only thing that can tell the two apart — the right column near
        // the bottom of the page is read after the left column, so it is
        // the LATER occurrence.
        let page = "L1 R1\nL2 R2\nL3 R1"
        let spoken = "L1 L2 L3\n\nR1 R2 R1"
        let (speech, offsets) = pdfChapter([spoken])
        XCTAssertEqual(
            pdfOffset(
                "R1",
                at: nil,
                onPage: page,
                pageIndex: 0,
                readingOrder: 0.9,
                offsets: offsets,
                speech: speech
            ),
            "L1 L2 L3\n\nR1 R2 ".utf16.count
        )
        // Without the geometry, the first occurrence wins.
        XCTAssertEqual(
            pdfOffset("R1", at: nil, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            "L1 L2 L3\n\n".utf16.count
        )
    }

    func testPDFSelectionGeometryOverridesItsLineContext() {
        // The line context says "R1" is the one right after "L3" — which in
        // the speech text is the FIRST R1, because PDFKit reads the page
        // across the gutter. The geometry says otherwise: the selection is
        // in the right column near the bottom, and the right column is read
        // AFTER the left one, so it is the SECOND R1. The line context is
        // not believed when the geometry contradicts it.
        let page = "L1 R1\nL2 R2\nL3 R1"
        let spoken = "L1 L2 L3\n\nR1 R2 R1"
        let (speech, offsets) = pdfChapter([spoken])
        let location = "L1 R1\nL2 R2\nL3 ".utf16.count
        XCTAssertEqual(
            pdfOffset(
                "R1",
                at: location,
                onPage: page,
                pageIndex: 0,
                readingOrder: 0.9,
                offsets: offsets,
                speech: speech
            ),
            "L1 L2 L3\n\nR1 R2 ".utf16.count
        )
    }

    func testPDFSelectionWithNoLocationTakesTheFirstOccurrence() {
        let page = "R1 R2 R1"
        let (speech, offsets) = pdfChapter([page])
        XCTAssertEqual(
            pdfOffset("R1", at: nil, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            0
        )
    }

    func testPDFSelectionLigatureIsUnfolded() {
        // An embedded font hands PDFKit the "ﬀ" ligature; the speech text
        // has "ff", the way PdfText.normalize mapped it.
        let page = "The e\u{FB00}ort of it."
        let spoken = "The effort of it."
        let (speech, offsets) = pdfChapter([spoken])
        XCTAssertEqual(
            pdfOffset("e\u{FB00}ort", at: "The ".utf16.count, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            "The ".utf16.count
        )
    }

    func testPDFSelectionSurvivesWhitespaceDifferences() {
        let page = "The quick   brown\nfox."
        let (speech, offsets) = pdfChapter(["The quick brown fox."])
        XCTAssertEqual(
            pdfOffset("quick   brown\nfox", at: "The ".utf16.count, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            "The ".utf16.count
        )
    }

    func testPDFSelectionIsConfinedToItsPage() {
        let (speech, offsets) = pdfChapter(["The cat is on the mat.", "A cat, a hat, a bat."])
        // "cat" occurs on the first page too, and first: the page is what
        // keeps the voice on the page the reader selected.
        XCTAssertEqual(
            pdfOffset("cat", at: 2, onPage: "A cat, a hat, a bat.", offsets: offsets, speech: speech),
            offsets[1].utf16Offset + 2
        )
    }

    func testPDFSelectionOnAPageTheSidecarDoesNotKnowFallsBackToTheChapter() {
        // A cache from before the sidecar existed: the passage is searched
        // in the whole chapter, and the first occurrence wins.
        let (speech, offsets) = pdfChapter(["The cat is on the mat.", "A cat, a hat, a bat."])
        XCTAssertEqual(
            pdfOffset("cat", at: 2, onPage: "A cat, a hat, a bat.", pageIndex: 7, offsets: offsets, speech: speech),
            4
        )
    }

    func testPDFSelectionNothingOnThePageReadsLikeStartsThePage() {
        let (speech, offsets) = pdfChapter(["Front matter.", "Some other words entirely.", "Later."])
        // The page the reader selected on speaks as something else (it was
        // OCR'd, say): the top of THAT page, not silence and not another page.
        XCTAssertEqual(
            pdfOffset("selected words", at: 4, onPage: "The selected words.", offsets: offsets, speech: speech),
            offsets[1].utf16Offset
        )
    }

    func testPDFSelectionNothingMatchesOnTheFirstPageIsZero() {
        let (speech, offsets) = pdfChapter(["Something else again.", "Later."])
        XCTAssertEqual(
            pdfOffset("selected words", at: 4, onPage: "The selected words.", pageIndex: 0, offsets: offsets, speech: speech),
            0
        )
    }

    func testPDFSelectionLocationOffThePageMeansNoLocation() {
        let page = "R1 R2 R1"
        let (speech, offsets) = pdfChapter([page])
        // NSNotFound is what PDFSelection.range(at:onPage:) reports for a
        // selection with no range on the page.
        XCTAssertEqual(
            pdfOffset("R1", at: NSNotFound, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            0
        )
        XCTAssertEqual(
            pdfOffset("R1", at: -1, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            0
        )
    }

    func testPDFSelectionPageRunsToTheNextSidecarEntryHoweverFar() {
        // Pages two and three carry no text, so they have no entry: the
        // second page's stretch runs to the FOURTH page's start.
        let (speech, offsets) = pdfChapter(["Cover.", "A plain page.", "", "", "The zephyr page."])
        XCTAssertEqual(offsets.count, 3)
        // The word is on page four only: looked for on page two, it is not
        // there — the second page's top, not the fourth page's word.
        XCTAssertEqual(
            pdfOffset("zephyr", at: 4, onPage: "The zephyr page.", pageIndex: 1, offsets: offsets, speech: speech),
            offsets[1].utf16Offset
        )
        // … and looked for on page FOUR, it is page four's.
        let fourth = offsets.last?.utf16Offset
        XCTAssertEqual(
            pdfOffset("zephyr", at: 4, onPage: "The zephyr page.", pageIndex: 4, offsets: offsets, speech: speech),
            fourth.map { $0 + "The ".utf16.count }
        )
    }

    func testPDFSelectionSidecarOrderDoesNotMatter() {
        let (speech, offsets) = pdfChapter(["Front matter.", "The quick brown fox.", "Later page."])
        let shuffled = [offsets[2], offsets[0], offsets[1]]
        XCTAssertEqual(
            pdfOffset("brown fox", at: "The quick ".utf16.count, onPage: "The quick brown fox.", offsets: shuffled, speech: speech),
            offsets[1].utf16Offset + "The quick ".utf16.count
        )
    }

    func testPDFSelectionLongerThanTheMatchLimitStillMaps() {
        // Twenty words of line, then a selection of eighty: only the first
        // sixty normalised characters of it are looked for.
        let words = (1...100).map { "word\($0)" }.joined(separator: " ")
        let page = words
        let (speech, offsets) = pdfChapter([words])
        let selection = (21...100).map { "word\($0)" }.joined(separator: " ")
        let location = (1...20).map { "word\($0) " }.joined().utf16.count
        XCTAssertEqual(
            pdfOffset(selection, at: location, onPage: page, pageIndex: 0, offsets: offsets, speech: speech),
            location
        )
    }

    func testPDFSelectionEmptyInputsAreNil() {
        let (speech, offsets) = pdfChapter(["Some text."])
        XCTAssertNil(pdfOffset("", at: 0, onPage: "Some text.", pageIndex: 0, offsets: offsets, speech: speech))
        XCTAssertNil(pdfOffset("Some", at: 0, onPage: "Some text.", pageIndex: 0, offsets: offsets, speech: ""))
        XCTAssertNil(pdfOffset(" \n ", at: 0, onPage: "Some text.", pageIndex: 0, offsets: offsets, speech: speech))
    }

    // MARK: - The slide deck's own shapes

    /// A deck paragraph, as the deck's page reports it: the BULLET is
    /// stripped (the engine never reads one), but the space that followed
    /// it in the DOM is still there. The engine reads the slide's text
    /// line by line, so the paragraph is one line of it.
    func testDeckParagraphWithStrippedBulletMapsOntoTheSlideText() {
        let speech = "Slide title\nThe quick brown fox jumps\nA second paragraph"
        // The DOM's block text: the bullet is gone, the space after it is
        // not.
        let block = " The quick brown fox jumps"
        // The selection starts at "brown" — 11 units into the block.
        // "Slide title\n" is 12 units and "The quick " is 10, so "brown"
        // starts at 22 in the slide's text.
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: block, blockOffset: 11, speechText: speech),
            22
        )
    }

    /// A deck table cell: the engine speaks the row's cells joined with
    /// ", ", so a cell's text is a piece of that line.
    func testDeckTableCellMapsOntoTheJoinedRow() {
        let speech = "Revenue, Costs, Total"
        XCTAssertEqual(
            SelectionOffsetMapper.speechOffset(blockText: "Costs", blockOffset: 0, speechText: speech),
            9
        )
    }
}
