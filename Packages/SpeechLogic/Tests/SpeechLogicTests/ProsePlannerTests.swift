import XCTest
@testable import SpeechLogic

/// The preview's cut: no piece taller than the budget, and no word lost
/// on the way. The device report was "most notes are getting truncated"
/// and "the bottom half did not render" — a text view past the GPU's
/// texture limit stops drawing below it. Both halves of that are pinned
/// here: the height invariant, block kind by block kind, and the
/// every-word-accounted-for check over each cut.
final class ProsePlannerTests: XCTestCase {

    private typealias Block = MarkdownText.MarkdownBlock
    private typealias Item = ProsePlanner.Item
    private typealias Span = MarkdownText.StyledSpan
    private typealias Piece = ProsePlanner.Piece

    /// The budget the app hands the planner on a 3× screen: the pixel
    /// ceiling, not the round 2,800.
    private var deviceBudget: ProsePlanner.Budget {
        var budget = ProsePlanner.Budget()
        budget.maxPoints = min(2_800, 8_192 / 3 * 0.85)
        return budget
    }

    /// ~120 characters of ordinary English.
    private func sentence(_ n: Int) -> String {
        "Sentence number \(n) is one more line of ordinary English prose about the way the reading view lays out a column of text."
    }

    private func smallBudget(_ maxPoints: CGFloat) -> ProsePlanner.Budget {
        var budget = deviceBudget
        budget.maxPoints = maxPoints
        return budget
    }

    // MARK: - Shape

    func testAShortNoteIsOnePiece() {
        let blocks = MarkdownText.blocks("""
        # Title

        First paragraph.

        - one
        - two

        Second paragraph.
        """)
        XCTAssertEqual(ProsePlanner.plan(blocks, budget: deviceBudget), [.prose(blocks.map { Piece($0) })])
    }

    func testABlockWithItsOwnRendererSplitsTheProse() {
        let blocks = MarkdownText.blocks("First paragraph.\n\n---\n\nSecond paragraph.\n\n```\ncode\n```")
        XCTAssertEqual(ProsePlanner.plan(blocks, budget: deviceBudget), [
            .prose([Piece(blocks[0])]),
            .block(.divider, joined: []),
            .prose([Piece(blocks[2])]),
            .block(.code(language: nil, text: "code"), joined: []),
        ])
    }

    func testEmptyNotePlansToNothing() {
        XCTAssertEqual(ProsePlanner.plan([], budget: deviceBudget).count, 0)
    }

    func testIsProse() {
        XCTAssertTrue(ProsePlanner.isProse(.heading(level: 1, text: "T", spans: [.plain("T")])))
        XCTAssertTrue(ProsePlanner.isProse(.paragraph(text: "p", spans: [.plain("p")])))
        XCTAssertTrue(ProsePlanner.isProse(.bulletList(items: [.init(text: "a"), .init(text: "b")])))
        XCTAssertTrue(ProsePlanner.isProse(.orderedList(items: [.init(text: "a")], start: 4)))

        let picture = Span(text: "pic", imageAlt: "pic", imageURL: "x.png")
        XCTAssertFalse(ProsePlanner.isProse(.paragraph(text: "pic", spans: [picture])))
        XCTAssertFalse(ProsePlanner.isProse(.heading(level: 2, text: "pic", spans: [picture])))
        XCTAssertFalse(ProsePlanner.isProse(.bulletList(items: [.init(text: "pic", spans: [picture])])))
        XCTAssertFalse(ProsePlanner.isProse(.quote("q", spans: [.plain("q")])))
        XCTAssertFalse(ProsePlanner.isProse(.code(language: nil, text: "c")))
        XCTAssertFalse(ProsePlanner.isProse(.table(headers: [[.plain("h")]], rows: [[ [.plain("c")] ]])))
        XCTAssertFalse(ProsePlanner.isProse(.divider))
        XCTAssertFalse(ProsePlanner.isProse(.image(alt: "a", url: "u")))
        XCTAssertFalse(ProsePlanner.isProse(.math(display: "x", spoken: "x")))
    }

    // MARK: - The invariant: no piece taller than the budget

    func testNoPieceOutgrowsThePointBudget() {
        var largeText = deviceBudget
        largeText.bodyFontSize = 25.5   // 150% Dynamic Type

        let cases: [(name: String, budget: ProsePlanner.Budget, note: String)] = [
            ("default size", deviceBudget, latinNote()),
            ("150%", largeText, latinNote()),
            ("CJK at 150%", largeText, cjkNote()),
        ]
        for c in cases {
            let blocks = MarkdownText.blocks(c.note)
            let items = ProsePlanner.plan(blocks, budget: c.budget)
            // The CJK paragraphs are each cut into pieces that fill the
            // budget on their own; only the Latin notes have room to group.
            if !c.name.hasPrefix("CJK") {
                XCTAssertTrue(items.contains { item in
                    if case .prose(let group) = item { return group.count > 1 }
                    return false
                }, "\(c.name): neighbouring prose should share a piece")
            }
            for item in items {
                switch item {
                case .prose(let group):
                    let height = group.reduce(CGFloat(0)) { $0 + ProsePlanner.estimatedHeight(of: $1.block, budget: c.budget) }
                    XCTAssertLessThanOrEqual(height, c.budget.maxPoints, "\(c.name): a prose piece is \(height) pt")
                case .block(let block, _):
                    let height = ProsePlanner.estimatedHeight(of: block, budget: c.budget)
                    XCTAssertLessThanOrEqual(height, c.budget.maxPoints + 1, "\(c.name): a \(kind(of: block)) piece is \(height) pt")
                }
            }
            XCTAssertEqual(compactText(of: items), compactText(of: blocks), "\(c.name): a cut lost text")
        }
    }

    func testWideGlyphTextIsCutByHeightNotByCharacterCount() {
        // The same 3,000 characters is a column of Latin and three columns
        // of CJK: a character cap would let this one through whole.
        let text = (0..<120).map { "这是第\($0)句用来测试特大字号下很长的中文段落" }.joined()
        var budget = deviceBudget
        budget.bodyFontSize = 25.5
        let pieces = paragraphBlocks(ProsePlanner.plan([.paragraph(text: text, spans: [.plain(text)])], budget: budget))
        XCTAssertGreaterThanOrEqual(pieces.count, 3)
        XCTAssertEqual(pieces.map(content).joined(), text, "every glyph back, in order")
        for piece in pieces {
            XCTAssertLessThanOrEqual(ProsePlanner.estimatedHeight(of: piece, budget: budget), budget.maxPoints)
        }
    }

    func testTextWithNoSentenceBreakIsStillCutToFit() {
        // A run-on with neither a period nor a space: the height decides
        // where it breaks, because a passage that never renders is the bug.
        let text = String(repeating: "a", count: 6_000)
        let pieces = paragraphBlocks(ProsePlanner.plan([.paragraph(text: text, spans: [.plain(text)])], budget: deviceBudget))
        XCTAssertGreaterThanOrEqual(pieces.count, 2)
        XCTAssertEqual(pieces.map(content).joined(), text)
        for piece in pieces {
            XCTAssertLessThanOrEqual(ProsePlanner.estimatedHeight(of: piece, budget: deviceBudget), deviceBudget.maxPoints)
        }
    }

    func testTheCharacterCapStillCutsShortLines() {
        // The character cap is the selection boundary: a drag-selection
        // cannot cross from one text view into the next.
        let text = (0..<20).map { sentence($0) }.joined(separator: " ")
        var budget = deviceBudget
        budget.maxChars = 500
        let pieces = paragraphBlocks(ProsePlanner.plan([.paragraph(text: text, spans: [.plain(text)])], budget: budget))
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { content($0).utf16.count <= 500 })
        XCTAssertEqual(pieces.map(content).joined(separator: " "), text)
    }

    func testThePiecesOfACutParagraphAreJoinedSoTheyReadAsOne() {
        // The pieces share a text view, and the view must meet them with a
        // line break — not the paragraph gap, or every long dictated note
        // reads as a stack of stumps.
        let text = (0..<60).map { sentence($0) }.joined(separator: " ")
        let pieces = prosePieces(ProsePlanner.plan([.paragraph(text: text, spans: [.plain(text)])], budget: smallBudget(900)))
        XCTAssertGreaterThan(pieces.count, 2)
        assertButtedTogether(pieces.map(\.joined))
        XCTAssertEqual(pieces.map { content($0.block) }.joined(separator: " "), text)
        XCTAssertTrue(pieces.allSatisfy { piece in
            if case .paragraph = piece.block { return true }
            return false
        }, "a paragraph cuts into paragraphs")
    }

    func testLargeTextMakesMorePieces() {
        let text = (0..<40).map { sentence($0) }.joined(separator: " ")
        let block = Block.paragraph(text: text, spans: [.plain(text)])
        var large = deviceBudget
        large.bodyFontSize = 25.5
        XCTAssertGreaterThan(ProsePlanner.plan([block], budget: large).count,
                             ProsePlanner.plan([block], budget: deviceBudget).count)
    }

    // MARK: - Each kind of block, cut its own way

    func testAnOversizedParagraphCutsAtSentencesAndKeepsEveryWord() {
        // Styled by hand so the styles can be checked after the cut.
        let spans = (0..<60).map { n -> Span in
            var span = Span(text: n == 0 ? sentence(n) : " " + sentence(n))
            span.bold = n % 2 == 0
            return span
        }
        let text = spans.map(\.text).joined()
        let pieces = paragraphBlocks(ProsePlanner.plan([.paragraph(text: text, spans: spans)], budget: smallBudget(900)))
        XCTAssertGreaterThan(pieces.count, 2)
        XCTAssertEqual(pieces.map(content).joined(separator: " "), text)
        for piece in pieces {
            // A cut lands where a SENTENCE starts, never inside one.
            let start = text.range(of: content(piece))?.lowerBound
            XCTAssertNotNil(start)
            if let start, start != text.startIndex {
                XCTAssertEqual(text[text.index(before: start)], " ", "cut inside a sentence: …\(content(piece).prefix(20))")
            }
            XCTAssertEqual(styledSpans(piece).map(\.text).joined(), content(piece), "spans and text disagree")
        }
        XCTAssertEqual(styledText(of: pieces), styledText(of: [.paragraph(text: text, spans: spans)]),
                       "a style lost at a cut")
    }

    func testAHeadingTooTallIsCutToo() {
        let text = (0..<60).map { sentence($0) }.joined(separator: " ")
        let headings = allBlocks(ProsePlanner.plan([.heading(level: 1, text: text, spans: [.plain(text)])], budget: smallBudget(1_000)))
            .compactMap { block -> (level: Int, text: String)? in
                if case .heading(let level, let text, _) = block { return (level, text) }
                return nil
            }
        XCTAssertGreaterThan(headings.count, 1)
        XCTAssertTrue(headings.allSatisfy { $0.level == 1 })
        XCTAssertEqual(headings.map { $0.text }.joined(separator: " "), text)
    }

    func testAnOversizedListKeepsItsNumberingAcrossCuts() {
        let items = (0..<80).map { MarkdownText.ListItem(text: "Item \($0). " + sentence($0)) }
        let plan = ProsePlanner.plan([.orderedList(items: items, start: 5)], budget: smallBudget(700))
        let lists = listPieces(plan)
        XCTAssertGreaterThan(lists.count, 1)
        XCTAssertEqual(lists.flatMap { $0.items }, items, "an item lost, doubled or reordered")
        XCTAssertEqual(lists.flatMap { MarkdownText.orderedListMarkers(for: $0.items, start: $0.start) },
                       MarkdownText.orderedListMarkers(for: items, start: 5),
                       "the numbers must run on across the cut")
        XCTAssertEqual(MarkdownText.orderedListMarkers(for: items, start: 5).first, "5.")
        XCTAssertEqual(MarkdownText.orderedListMarkers(for: items, start: 5).last, "84.")
        assertButtedTogether(lists.map { $0.joined })
        for piece in lists {
            XCTAssertLessThanOrEqual(
                ProsePlanner.estimatedHeight(of: .orderedList(items: piece.items, start: piece.start), budget: smallBudget(700)),
                smallBudget(700).maxPoints + 1)
        }
    }

    func testAnOversizedListItemKeepsItsHeadInTheListAndItsTailAsProse() {
        let longText = (0..<80).map { sentence($0) }.joined(separator: " ")
        let items = [
            MarkdownText.ListItem(text: "short one"),
            MarkdownText.ListItem(text: longText),
            MarkdownText.ListItem(text: "short two"),
        ]
        let budget = smallBudget(900)
        let plan = ProsePlanner.plan([.bulletList(items: items)], budget: budget)
        let heads = allBlocks(plan).flatMap { block -> [MarkdownText.ListItem] in
            if case .bulletList(let items) = block { return items }
            return []
        }
        XCTAssertEqual(heads.count, 3, "the long item keeps its head as an item: \(heads.map { String($0.text.prefix(30)) })")
        XCTAssertTrue(heads[1].text.hasPrefix(sentence(0)))
        XCTAssertLessThan(heads[1].text.count, longText.count)
        XCTAssertEqual(compactText(of: plan), compactText(of: [.bulletList(items: items)]))
        for block in allBlocks(plan) {
            XCTAssertLessThanOrEqual(ProsePlanner.estimatedHeight(of: block, budget: budget), budget.maxPoints)
        }
    }

    func testACodeBlockThatFitsIsOnePiece() {
        let text = (0..<20).map { "line \($0) of the block" }.joined(separator: "\n")
        XCTAssertEqual(ProsePlanner.plan([.code(language: "swift", text: text)], budget: deviceBudget), [
            .block(.code(language: "swift", text: text), joined: []),
        ])
    }

    func testACodeBlockTooTallCutsAtLineBreaksAndKeepsEveryLine() {
        let lines = (0..<400).map { "line \($0) of the block" }
        let budget = smallBudget(800)
        let pieces = ProsePlanner.plan([.code(language: "swift", text: lines.joined(separator: "\n"))], budget: budget)
            .compactMap { item -> (language: String?, text: String, joined: Set<ProsePlanner.Join>)? in
                if case .block(.code(let language, let text), let joined) = item { return (language, text, joined) }
                return nil
            }
        XCTAssertGreaterThan(pieces.count, 2)
        XCTAssertEqual(pieces.map { $0.text }.joined(separator: "\n"), lines.joined(separator: "\n"))
        XCTAssertEqual(pieces.first?.language, "swift", "the first piece keeps the language label")
        XCTAssertTrue(pieces.dropFirst().allSatisfy { $0.language == nil })
        assertButtedTogether(pieces.map { $0.joined })
        for piece in pieces {
            XCTAssertLessThanOrEqual(
                ProsePlanner.estimatedHeight(of: .code(language: piece.language, text: piece.text), budget: budget),
                budget.maxPoints)
        }
    }

    func testAQuoteTooTallCutsAtSentencesAndButtsTogether() {
        let text = (0..<60).map { sentence($0) }.joined(separator: " ")
        let budget = smallBudget(900)
        let pieces = ProsePlanner.plan([.quote(text, spans: [.plain(text)])], budget: budget)
            .compactMap { item -> (text: String, joined: Set<ProsePlanner.Join>)? in
                if case .block(.quote(let text, _), let joined) = item { return (text, joined) }
                return nil
            }
        XCTAssertGreaterThan(pieces.count, 2)
        XCTAssertEqual(pieces.map { $0.text }.joined(separator: " "), text)
        assertButtedTogether(pieces.map { $0.joined })
        for piece in pieces {
            XCTAssertLessThanOrEqual(
                ProsePlanner.estimatedHeight(of: .quote(piece.text, spans: [.plain(piece.text)]), budget: budget),
                budget.maxPoints)
        }
    }

    func testATableTooTallCutsBetweenRowsAndRepeatsTheHeader() {
        let headers = [[Span.plain("Name")], [.plain("Notes")]]
        let rows = (0..<150).map { n in
            [[Span.plain("row \(n)")], [.plain(sentence(n % 60))]]
        }
        let budget = smallBudget(1_200)
        let plan = ProsePlanner.plan([.table(headers: headers, rows: rows)], budget: budget)
        let pieces = plan.compactMap { item -> (headers: [[Span]], rows: [[[Span]]], joined: Set<ProsePlanner.Join>)? in
            if case .block(.table(let headers, let rows), let joined) = item { return (headers, rows, joined) }
            return nil
        }
        XCTAssertGreaterThan(pieces.count, 2)
        XCTAssertEqual(pieces.flatMap { $0.rows }, rows, "a row lost, doubled or reordered")
        XCTAssertTrue(pieces.allSatisfy { $0.headers == headers }, "every piece carries the header row")
        assertButtedTogether(pieces.map { $0.joined })
        for piece in pieces {
            XCTAssertLessThanOrEqual(
                ProsePlanner.estimatedHeight(of: .table(headers: piece.headers, rows: piece.rows), budget: budget),
                budget.maxPoints + 1)
        }
    }

    func testAParagraphWithPicturesCutsBetweenThem() {
        let lead = (0..<30).map { sentence($0) }.joined(separator: " ")
        let tail = (30..<60).map { sentence($0) }.joined(separator: " ")
        let picture = Span(text: "a chart", imageAlt: "a chart", imageURL: "chart.png")
        let spans = [Span.plain(lead), picture, .plain(" " + tail)]
        let budget = smallBudget(900)
        let plan = ProsePlanner.plan([.paragraph(text: spans.map(\.text).joined(), spans: spans)], budget: budget)
        XCTAssertEqual(plan.filter { item in
            if case .block(.image(let alt, let url), _) = item { return alt == "a chart" && url == "chart.png" }
            return false
        }.count, 1, "the picture is drawn once, whole")
        let pieces = paragraphBlocks(plan)
        XCTAssertGreaterThan(pieces.count, 2)
        for piece in pieces {
            XCTAssertLessThanOrEqual(ProsePlanner.estimatedHeight(of: piece, budget: budget), budget.maxPoints)
        }
        XCTAssertEqual(compactText(of: plan), compactText(of: [.paragraph(text: spans.map(\.text).joined(), spans: spans)]))
    }

    // MARK: - Fixtures

    /// A note with every kind of block, long enough to need cutting at
    /// 150%: headings, long paragraphs, lists, a quote, code and a table.
    private func latinNote() -> String {
        var parts: [String] = []
        for section in 0..<8 {
            parts.append("## Section \(section)")
            parts.append((0..<12).map { sentence(section * 12 + $0) }.joined(separator: " "))
            parts.append((0..<10).map { sentence(200 + $0 + section) }.joined(separator: " "))
            parts.append((0..<6).map { "- item \($0): " + sentence(100 + $0) }.joined(separator: "\n"))
            parts.append((0..<8).map { "\($0 + 1). " + sentence(300 + $0) }.joined(separator: "\n"))
            parts.append("> " + (0..<10).map { sentence(400 + $0) }.joined(separator: " "))
            parts.append("```\n" + (0..<60).map { "let value\($0) = \($0) * 2 // line \($0)" }.joined(separator: "\n") + "\n```")
            parts.append("| a | b |\n|---|---|\n" + (0..<40).map { "| \($0) | \(sentence(500 + $0)) |" }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    /// Chinese with no spaces: one "word" per paragraph as far as any
    /// whitespace-based check is concerned.
    private func cjkNote() -> String {
        (0..<40).map { n in
            (0..<100).map { "这是第\(n)段里的第\($0)句话用来测试阅读视图在特大字号下如何切分很长的中文段落" }.joined()
        }.joined(separator: "\n\n")
    }

    // MARK: - Helpers

    /// Every block of the plan, in reading order.
    private func allBlocks(_ items: [Item]) -> [Block] {
        items.flatMap { item -> [Block] in
            switch item {
            case .prose(let group): return group.map(\.block)
            case .block(let block, _): return [block]
            }
        }
    }

    /// Every piece in a prose group, with the edges it shares.
    private func prosePieces(_ items: [Item]) -> [Piece] {
        items.flatMap { if case .prose(let group) = $0 { return group }; return [] }
    }

    /// Every list piece in the prose groups, with the edges it shares.
    private func listPieces(_ items: [Item]) -> [(items: [MarkdownText.ListItem], start: Int, joined: Set<ProsePlanner.Join>)] {
        prosePieces(items).compactMap { piece in
            if case .orderedList(items: let items, start: let start) = piece.block { return (items, start, piece.joined) }
            return nil
        }
    }

    /// Every paragraph in the plan, grouped or on its own.
    private func paragraphBlocks(_ items: [Item]) -> [Block] {
        allBlocks(items).filter { if case .paragraph = $0 { return true }; return false }
    }

    private func kind(of block: Block) -> String {
        switch block {
        case .heading: return "heading"
        case .paragraph: return "paragraph"
        case .bulletList: return "bullet list"
        case .orderedList: return "ordered list"
        case .quote: return "quote"
        case .code: return "code"
        case .divider: return "divider"
        case .image: return "image"
        case .table: return "table"
        case .math: return "math"
        }
    }

    /// What a reader reads in a block. A table's HEADER row is left out:
    /// every piece of a cut table repeats it, and the dedicated table test
    /// checks that it does.
    private func content(_ block: Block) -> String {
        func join(_ spans: [Span]) -> String { spans.map(\.text).joined() }
        switch block {
        case .heading(_, let text, _), .paragraph(let text, _), .quote(let text, _), .code(_, let text):
            return text
        case .bulletList(let items), .orderedList(let items, _):
            return items.map(\.text).joined(separator: "\n")
        case .table(_, let rows):
            return rows.flatMap { $0.map(join) }.joined(separator: "\n")
        case .image(let alt, _):
            return alt
        case .math(let display, _):
            return display
        case .divider:
            return ""
        }
    }

    private func styledSpans(_ block: Block) -> [Span] {
        switch block {
        case .heading(_, _, let spans), .paragraph(_, let spans), .quote(_, let spans):
            return spans
        default:
            return []
        }
    }

    /// Every character of text in a plan, whitespace dropped — the form in
    /// which a cut that only trims edges loses nothing.
    private func compactText(of items: [Item]) -> String {
        compactText(of: allBlocks(items))
    }

    private func compactText(of blocks: [Block]) -> String {
        blocks.map(content).joined().filter { !$0.isWhitespace }
    }

    /// Text with its style marked per span, so a bold run that came back
    /// plain (or vice versa) after a cut shows up as a different string.
    private func styledText(of blocks: [Block]) -> String {
        blocks.flatMap(styledSpans).map { span -> String in
            var marks = ""
            if span.bold { marks += "B" }
            if span.italic { marks += "I" }
            if span.code { marks += "C" }
            let body = span.text.filter { !$0.isWhitespace }
            return marks + "{" + body + "}"
        }.joined()
    }

    /// The first piece of a cut block is open at the bottom, the last at
    /// the top, and every piece between at both.
    private func assertButtedTogether(_ joins: [Set<ProsePlanner.Join>], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(joins.first, [.bottom], file: file, line: line)
        XCTAssertEqual(joins.last, [.top], file: file, line: line)
        for joined in joins.dropFirst().dropLast() {
            XCTAssertEqual(joined, [.top, .bottom], file: file, line: line)
        }
    }
}
