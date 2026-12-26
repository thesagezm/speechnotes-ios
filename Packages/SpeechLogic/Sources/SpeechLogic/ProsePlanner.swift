import Foundation

/// How the preview cuts a note into pieces no view can outrun.
///
/// The preview draws prose through non-scrolling native text views, and a
/// view taller than a GPU texture (16,384 px — about 5,400 pt on a 3×
/// screen) simply stops rendering below that line. The old planner bounded
/// a piece by CHARACTERS (12,000), which is some 3,000 pt at the default
/// text size and five times the limit at 150% — the device reports "most
/// notes are getting truncated" and "the bottom half did not render" are
/// that line. Read-along was immune because it draws in small lazy rows.
///
/// So the budget is in POINTS. A piece is cut when its estimated height
/// would pass `maxPoints` — at a block boundary wherever possible, and
/// inside a block only when the block alone is too tall: a paragraph or a
/// quote at sentence boundaries, code at line breaks, a list between
/// top-level items, a table between rows. The character cap stays as a
/// second bound, because it is also the selection boundary: a
/// drag-selection cannot cross from one text view into the next.
///
/// PURE: the estimate is a character-width model, not a layout, so it
/// builds and tests on Linux. It errs high on purpose (a `safety` factor
/// over every estimate): a piece that comes out shorter than predicted
/// costs nothing, one that comes out taller is the bug this exists to
/// prevent.
public enum ProsePlanner {

    /// A piece the preview draws.
    public enum Item: Equatable, Sendable {
        /// Prose blocks sharing one native text view.
        case prose([Piece])
        /// One block with its own renderer. `joined` names the edges that
        /// continue into a neighbouring piece, so a code block or a quote
        /// cut in two draws without a seam there.
        case block(MarkdownText.MarkdownBlock, joined: Set<Join>)
    }

    /// An edge across which a cut block continues.
    /// A block of the plan and the edges it SHARES with the block next to
    /// it — the two halves of one paragraph, list, code block, quote or
    /// table that was cut to fit.
    public struct Piece: Equatable, Sendable {
        public let block: MarkdownText.MarkdownBlock
        public let joined: Set<Join>

        public init(_ block: MarkdownText.MarkdownBlock, joined: Set<Join> = []) {
            self.block = block
            self.joined = joined
        }
    }

    public enum Join: Hashable, Sendable {
        /// The block continues the one before it.
        case top
        /// The block continues into the one after it.
        case bottom
    }

    public struct Budget: Equatable, Sendable {
        /// The estimated height one native text view may reach.
        public var maxPoints: CGFloat = 2_800
        /// The characters one text view may hold — the selection boundary.
        public var maxChars: Int = 12_000
        /// The width the prose is laid out in, inside the preview's gutters.
        public var width: CGFloat = 358
        public var bodyFontSize: CGFloat = 17
        /// Extra leading between lines inside a paragraph.
        public var lineSpacing: CGFloat = 6
        public var blockGap: CGFloat = 16
        public var listRowSpacing: CGFloat = 9
        /// Clearance above a heading (both tiers averaged).
        public var headingTop: CGFloat = 18
        public var headingBottom: CGFloat = 9
        /// Point sizes for heading levels 1…5; deeper levels repeat the last.
        public var headingFontSizes: [CGFloat] = [34, 28, 22, 17, 15]
        public var codeFontSize: CGFloat = 13
        /// Every estimate is multiplied by this before it is compared with
        /// the budget — the model's own margin for being wrong.
        public var safety: CGFloat = 1.15

        public init() {}

        /// The font's own line height at `fontSize`, before the user's
        /// line spacing (which goes BETWEEN lines).
        public func lineHeight(at fontSize: CGFloat) -> CGFloat {
            fontSize * 1.2
        }

        public func headingSize(_ level: Int) -> CGFloat {
            guard headingFontSizes.isEmpty == false else { return bodyFontSize * 1.2 }
            let index = min(headingFontSizes.count - 1, max(0, level - 1))
            return headingFontSizes[index]
        }
    }

    public static func plan(_ blocks: [MarkdownText.MarkdownBlock], budget: Budget) -> [Item] {
        var chunker = Chunker(budget: budget)
        for block in blocks {
            chunker.consume(block)
        }
        chunker.flushProse()
        return chunker.items
    }

    /// Whether a block belongs in the native prose text view.
    ///
    /// The quote keeps its SwiftUI renderer — its vertical rule is drawn
    /// there, and a text view has no paragraph border. A block carrying an
    /// INLINE IMAGE does too: the picture is a SwiftUI view, so the whole
    /// block stays on the SwiftUI path (the prose text view cannot draw a
    /// picture inline).
    public static func isProse(_ block: MarkdownText.MarkdownBlock) -> Bool {
        switch block {
        case .heading(_, _, let spans):
            return !spans.contains(where: \.isImage)
        case .paragraph(_, let spans):
            return !spans.contains(where: \.isImage)
        case .bulletList(let items), .orderedList(let items, _):
            return !items.contains { item in
                item.spans.contains(where: \.isImage)
            }
        default:
            return false
        }
    }

    /// The text of a block as the reader sees it, in UTF-16 units — the
    /// same units the sentence cut works in.
    public static func characterCount(of block: MarkdownText.MarkdownBlock) -> Int {
        func count(_ spans: [MarkdownText.StyledSpan]) -> Int {
            spans.reduce(0) { $0 + $1.text.utf16.count }
        }
        switch block {
        case .heading(_, _, let spans), .paragraph(_, let spans), .quote(_, let spans):
            return count(spans)
        case .bulletList(let items), .orderedList(let items, _):
            return items.reduce(0) { $0 + $1.text.utf16.count }
        case .code(_, let text):
            return text.utf16.count
        case .image:
            return 0
        case .table(let headers, let rows):
            return headers.reduce(0) { $0 + count($1) } + rows.reduce(0) { $0 + $1.reduce(0) { $0 + count($1) } }
        case .math(let display, _):
            return display.utf16.count
        case .divider:
            return 0
        }
    }

    // MARK: - The estimate

    /// How tall a block comes out on screen, with the safety factor in.
    public static func estimatedHeight(of block: MarkdownText.MarkdownBlock, budget: Budget) -> CGFloat {
        switch block {
        case .heading(let level, _, let spans):
            return budget.safety * (textHeight(spans, fontSize: budget.headingSize(level), width: budget.width, budget: budget)
                + budget.headingTop + budget.headingBottom)
        case .paragraph(_, let spans):
            return budget.safety * (textHeight(spans, fontSize: budget.bodyFontSize, width: budget.width, budget: budget) + budget.blockGap)
        case .quote(_, let spans):
            // The SwiftUI quote: a 3pt rule and 10pt of air before the text.
            return budget.safety * (textHeight(spans, fontSize: budget.bodyFontSize, width: budget.width - 13, budget: budget) + budget.blockGap)
        case .bulletList(let items), .orderedList(let items, _):
            return listHeight(items, budget: budget)
        case .code(_, let text):
            let lines = max(1, text.split(separator: "\n", omittingEmptySubsequences: false).count)
            return budget.safety * (CGFloat(lines) * budget.codeFontSize * 1.3 + 20 + budget.blockGap)
        case .table(let headers, let rows):
            let cellWidth = tableCellWidth(columns: max(headers.count, rows.map(\.count).max() ?? 0), budget: budget)
            var total = rowHeight(headers, cellWidth: cellWidth, budget: budget)
            for row in rows { total += rowHeight(row, cellWidth: cellWidth, budget: budget) }
            return budget.safety * (total + budget.blockGap)
        case .image:
            // As wide as the column, and most pictures are taller than 4:3 is short.
            return budget.width * 0.75 + 14 + budget.blockGap
        case .math:
            return budget.safety * (budget.lineHeight(at: budget.bodyFontSize) * 1.15 + 12 + budget.blockGap)
        case .divider:
            return 21
        }
    }

    /// One list, item by item: the last row closes with the block gap, the
    /// others with the list's own row gap.
    public static func listHeight(_ items: [MarkdownText.ListItem], budget: Budget) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        var total: CGFloat = 0
        for (index, item) in items.enumerated() {
            total += listItemHeight(item, budget: budget)
            total += index == items.count - 1 ? budget.blockGap : budget.listRowSpacing
        }
        return budget.safety * total
    }

    private static func listItemHeight(_ item: MarkdownText.ListItem, budget: Budget) -> CGFloat {
        let spans = item.spans.isEmpty ? [.plain(item.text)] : item.spans
        return textHeight(spans, fontSize: budget.bodyFontSize, width: budget.width - listItemIndent(item), budget: budget)
    }

    /// The marker column, hanging in the margin: 26pt at least, plus 16pt
    /// per nesting level.
    static func listItemIndent(_ item: MarkdownText.ListItem) -> CGFloat {
        CGFloat(max(0, item.level)) * 16 + 26
    }

    private static func tableCellWidth(columns: Int, budget: Budget) -> CGFloat {
        let columnCount = CGFloat(max(1, columns))
        return max(40, (budget.width - columnCount * 16) / columnCount)
    }

    private static func rowHeight(_ row: [[MarkdownText.StyledSpan]], cellWidth: CGFloat, budget: Budget) -> CGFloat {
        let lines = row.map { lineCount(of: $0, fontSize: budget.bodyFontSize, width: cellWidth) }.max() ?? 1
        return CGFloat(lines) * budget.lineHeight(at: budget.bodyFontSize) + CGFloat(max(0, lines - 1)) * budget.lineSpacing + 8
    }

    /// Lines × line height, the user's line spacing between them.
    static func textHeight(
        _ spans: [MarkdownText.StyledSpan],
        fontSize: CGFloat,
        width: CGFloat,
        budget: Budget
    ) -> CGFloat {
        let lines = lineCount(of: spans, fontSize: fontSize, width: width)
        return CGFloat(lines) * budget.lineHeight(at: fontSize) + CGFloat(max(0, lines - 1)) * budget.lineSpacing
    }

    /// How many lines `spans` take in `width`.
    public static func lineCount(of spans: [MarkdownText.StyledSpan], fontSize: CGFloat, width: CGFloat) -> Int {
        var counter = LineCounter(width: width)
        counter.add(spans, fontSize: fontSize)
        return counter.count
    }

    /// The running line count behind `lineCount`. Fed spans in text order,
    /// it measures a long paragraph once as the cut walks it, instead of
    /// once per candidate piece.
    struct LineCounter {
        private let width: CGFloat
        private var closedLines = 0
        private var lineWidth: CGFloat = 0

        init(width: CGFloat) {
            self.width = width
        }

        /// The lines so far: the closed ones plus the one being filled.
        var count: Int {
            // Words do not fill a line exactly — the ragged right edge
            // costs about a tenth of every line.
            closedLines + max(1, Int(((lineWidth * 1.12) / max(width, 1)).rounded(.up)))
        }

        mutating func add(_ spans: [MarkdownText.StyledSpan], fontSize: CGFloat) {
            guard width > 1 else { return }
            for span in spans {
                if span.isImage {
                    closeLine()
                    continue
                }
                // An inline code span is set a size down (callout) in a face
                // that is a fifth wider — a wash, bar a few percent.
                let scale = (span.code ? 1.056 : 1) * (span.bold ? 1.06 : 1) * fontSize
                for scalar in span.text.unicodeScalars {
                    if scalar == "\n" {
                        closeLine()
                    } else {
                        lineWidth += ProsePlanner.glyphFraction(scalar) * scale
                    }
                }
            }
        }

        private mutating func closeLine() {
            closedLines += max(1, Int(((lineWidth * 1.12) / width).rounded(.up)))
            lineWidth = 0
        }
    }

    /// The width of one character, as a fraction of the font size.
    ///
    /// Three tiers for Latin text (SF's own averages: narrow, ordinary,
    /// wide), and a full square for everything that sets on an em box —
    /// CJK, emoji, arrows and symbols. The model only has to be right on
    /// average; a wrong tier costs a few percent on one line.
    private static func glyphFraction(_ scalar: Unicode.Scalar) -> CGFloat {
        switch scalar.value {
        // space . , ; : ' ! | ( ) [ ] { } " * ` i j l t f r I
        case 32, 46, 44, 59, 58, 39, 33, 124, 40, 41, 91, 93, 123, 125, 34, 42, 96, 105, 106, 108, 116, 102, 114, 73:
            return 0.3
        // m w M W @ % &
        case 109, 119, 77, 87, 64, 37, 38:
            return 0.85
        // A–Z
        case 65...90:
            return 0.66
        // 0–9
        case 48...57:
            return 0.56
        // Everything else ASCII.
        case 0...127:
            return 0.5
        // Latin-1 letters with diacritics, Greek, Cyrillic, Hebrew and
        // Arabic set about like Latin.
        case 0x80...0x24F, 0x370...0x5FF, 0x900...0x10FF:
            return 0.56
        // Dashes and curly quotes: narrower than a box, wider than a letter.
        case 0x2000...0x206F:
            return 0.6
        // An em box: symbols, arrows and emoji, CJK, Hangul jamo and
        // syllables, the CJK compatibility forms, fullwidth forms, and the
        // private-use plane the maths guards live in.
        case 0x2070...0x2BFF, 0x2E80...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7FF,
             0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0x1F000...0x1FAFF, 0xE000...0xF8FF:
            return 1.0
        default:
            return 0.7
        }
    }

    // MARK: - The cut

    private struct Chunker {
        let budget: Budget
        /// Characters one piece may hold: the selection cap, or as many as
        /// fit the height budget — whichever is smaller. At the default
        /// text size the cap wins and nothing changes; at 150% the height
        /// does, which is the point.
        let pieceMaxChars: Int
        private(set) var items: [Item] = []
        private var group: [Piece] = []
        private var groupHeight: CGFloat = 0
        private var groupChars = 0

        init(budget: Budget) {
            self.budget = budget
            let charactersPerLine = max(8, Int(budget.width / (budget.bodyFontSize * 0.5)))
            let lines = max(1, Int(budget.maxPoints / (budget.lineHeight(at: budget.bodyFontSize) + budget.lineSpacing)))
            // Three quarters of a full page of text: the model's margin again.
            self.pieceMaxChars = max(400, min(budget.maxChars, charactersPerLine * lines * 3 / 4))
        }

        mutating func consume(_ block: MarkdownText.MarkdownBlock) {
            guard ProsePlanner.isProse(block) else {
                flushProse()
                emit(block)
                return
            }
            let height = ProsePlanner.estimatedHeight(of: block, budget: budget)
            let chars = ProsePlanner.characterCount(of: block)
            if height <= budget.maxPoints, chars <= budget.maxChars {
                add(Piece(block), height: height, chars: chars)
                return
            }
            // Too tall for a text view even on its own — cut it.
            for piece in prosePieces(of: block) {
                add(piece, height: ProsePlanner.estimatedHeight(of: piece.block, budget: budget),
                    chars: ProsePlanner.characterCount(of: piece.block))
            }
        }

        mutating func flushProse() {
            guard !group.isEmpty else { return }
            items.append(.prose(group))
            group = []
            groupHeight = 0
            groupChars = 0
        }

        /// The chunk closes BEFORE the block that would overflow it, so a
        /// chunk never holds more than the budget.
        private mutating func add(_ piece: Piece, height: CGFloat, chars: Int) {
            if !group.isEmpty, groupHeight + height > budget.maxPoints || groupChars + chars > budget.maxChars {
                flushProse()
            }
            group.append(piece)
            groupHeight += height
            groupChars += chars
        }

        /// A prose block that is too tall, as pieces that are not. The
        /// pieces carry their joins, so the text view that draws them meets
        /// the halves with a line break and not a paragraph gap.
        private func prosePieces(of block: MarkdownText.MarkdownBlock) -> [Piece] {
            switch block {
            case .heading(let level, _, let spans):
                let parts = sentencePieces(spans, fontSize: budget.headingSize(level), width: budget.width,
                                           gap: budget.headingTop + budget.headingBottom)
                return zip(parts, joins(count: parts.count)).map { spans, joined in
                    Piece(.heading(level: level, text: spans.map(\.text).joined(), spans: spans), joined: joined)
                }
            case .paragraph(_, let spans):
                let parts = sentencePieces(spans, fontSize: budget.bodyFontSize, width: budget.width, gap: budget.blockGap)
                return zip(parts, joins(count: parts.count)).map { part, joined in
                    Piece(.paragraph(text: part.map(\.text).joined(), spans: part), joined: joined)
                }
            case .bulletList(let items):
                return listPieces(items, ordered: false, start: 1)
            case .orderedList(let items, let start):
                return listPieces(items, ordered: true, start: start)
            default:
                return [Piece(block)]
            }
        }

        /// `joins(count: 3)` is `[.bottom], [.top, .bottom], [.top]` — one
        /// entry per piece, each naming the edges it shares.
        private func joins(count: Int) -> [Set<Join>] {
            (0..<count).map { index in
                var joined: Set<Join> = []
                if index > 0 { joined.insert(.top) }
                if index < count - 1 { joined.insert(.bottom) }
                return joined
            }
        }

        /// A block with its own renderer — cut when it is too tall alone,
        /// whole when it is not.
        private mutating func emit(_ block: MarkdownText.MarkdownBlock) {
            let tooTall = ProsePlanner.estimatedHeight(of: block, budget: budget) > budget.maxPoints
                || ProsePlanner.characterCount(of: block) > budget.maxChars
            switch block {
            case .code(let language, let text):
                codePieces(language: language, text: text)
            case .quote(_, let spans) where tooTall:
                let pieces = sentencePieces(spans, fontSize: budget.bodyFontSize,
                                            width: budget.width - 13, gap: budget.blockGap)
                for (index, piece) in pieces.enumerated() {
                    var joined: Set<Join> = []
                    if index > 0 { joined.insert(.top) }
                    if index < pieces.count - 1 { joined.insert(.bottom) }
                    items.append(.block(.quote(piece.map(\.text).joined(), spans: piece), joined: joined))
                }
            case .paragraph(_, let spans) where tooTall:
                // A paragraph with a picture in it: the picture ends a
                // piece, and the prose between pictures cuts at sentences.
                var run: [MarkdownText.StyledSpan] = []
                // Whether the item before this run's first piece is a piece
                // of this same paragraph (and not the picture that ended
                // the run before).
                var runButts = false
                func flushRun() {
                    guard !run.isEmpty else { return }
                    let pieces = sentencePieces(run, fontSize: budget.bodyFontSize, width: budget.width, gap: budget.blockGap)
                    for (index, piece) in pieces.enumerated() {
                        var joined: Set<Join> = []
                        if index > 0 || runButts { joined.insert(.top) }
                        if index < pieces.count - 1 { joined.insert(.bottom) }
                        items.append(.block(.paragraph(text: piece.map(\.text).joined(), spans: piece), joined: joined))
                    }
                    runButts = true
                    run = []
                }
                for span in spans {
                    if span.isImage {
                        flushRun()
                        runButts = false
                        items.append(.block(.image(alt: span.imageAlt ?? "", url: span.imageURL ?? ""), joined: []))
                    } else {
                        run.append(span)
                    }
                }
                flushRun()
            case .table(let headers, let rows) where tooTall:
                tablePieces(headers: headers, rows: rows)
            default:
                items.append(.block(block, joined: []))
            }
        }

        /// Code at line breaks. The first piece keeps the language label.
        private mutating func codePieces(language: String?, text: String) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let linePoints = budget.codeFontSize * 1.3 * budget.safety
            let perPiece = max(8, Int((budget.maxPoints - 40 * budget.safety) / linePoints))
            guard lines.count > perPiece else {
                items.append(.block(.code(language: language, text: text), joined: []))
                return
            }
            var start = 0
            while start < lines.count {
                let end = min(lines.count, start + perPiece)
                var joined: Set<Join> = []
                if start > 0 { joined.insert(.top) }
                if end < lines.count { joined.insert(.bottom) }
                items.append(.block(
                    .code(language: start == 0 ? language : nil, text: lines[start..<end].joined(separator: "\n")),
                    joined: joined
                ))
                start = end
            }
        }

        /// Rows packed by height, the header row repeated on every piece,
        /// the pieces butted together so they read as one table.
        private mutating func tablePieces(headers: [[MarkdownText.StyledSpan]], rows: [[[MarkdownText.StyledSpan]]]) {
            let columns = max(headers.count, rows.map(\.count).max() ?? 0)
            let cellWidth = ProsePlanner.tableCellWidth(columns: columns, budget: budget)
            let headerHeight = ProsePlanner.rowHeight(headers, cellWidth: cellWidth, budget: budget) * budget.safety
            // The header rides on every piece, so it is budgeted first.
            let room = max(120, budget.maxPoints - headerHeight)
            var piece: [[[MarkdownText.StyledSpan]]] = []
            var height: CGFloat = 0
            var emitted = 0
            for row in rows {
                let rowPoints = ProsePlanner.rowHeight(row, cellWidth: cellWidth, budget: budget) * budget.safety
                if !piece.isEmpty, height + rowPoints > room {
                    // Every piece but the first is also open at the top.
                    items.append(.block(.table(headers: headers, rows: piece),
                                        joined: emitted > 0 ? [.top, .bottom] : [.bottom]))
                    emitted += 1
                    piece = []
                    height = 0
                }
                piece.append(row)
                height += rowPoints
            }
            if !piece.isEmpty {
                var joined: Set<Join> = []
                if emitted > 0 { joined.insert(.top) }
                items.append(.block(.table(headers: headers, rows: piece), joined: joined))
            }
        }

        /// A too-tall list, cut before a top-level item. An item that is
        /// too tall on its own keeps its head in the list and its tail
        /// follows as paragraphs. Runs of the list butt together; a tail
        /// paragraph keeps the block gap.
        private func listPieces(_ items: [MarkdownText.ListItem], ordered: Bool, start: Int) -> [Piece] {
            var pieces: [Piece] = []
            var run: [MarkdownText.ListItem] = []
            // Each row with its gap — the block gap, the wider one, so the
            // list that comes out never stands taller than the run measured.
            var runRows: [CGFloat] = []
            var runHeight: CGFloat = 0
            var runChars = 0
            // The number the first top-level item of the run wears.
            var runStart = start
            let gap = budget.blockGap * budget.safety
            /// Whether a piece is a run of THIS list (and not the tail
            /// paragraph of an oversized item).
            func isRun(_ piece: Piece) -> Bool {
                if case .orderedList = piece.block { return ordered }
                if case .bulletList = piece.block { return !ordered }
                return false
            }

            /// The run so far as a list block. With `keepingFrom`, the items
            /// from there on stay back and open the next piece.
            func closeRun(keepingFrom: Int? = nil) {
                let closing = keepingFrom ?? run.count
                guard closing > 0 else { return }
                let head = Array(run[0..<closing])
                pieces.append(Piece(ordered
                    ? .orderedList(items: head, start: runStart)
                    : .bulletList(items: head)))
                runStart += head.filter { $0.level <= 0 }.count
                run.removeFirst(closing)
                runRows.removeFirst(closing)
                runHeight = runRows.reduce(0, +)
                runChars = run.reduce(0) { $0 + $1.text.utf16.count }
            }

            for item in items {
                let height = ProsePlanner.listItemHeight(item, budget: budget) * budget.safety
                let chars = item.text.utf16.count
                if height + gap <= budget.maxPoints, chars <= budget.maxChars {
                    let over = runHeight + height + gap > budget.maxPoints || runChars + chars > budget.maxChars
                    if !run.isEmpty, over {
                        // A cut lands before a TOP-LEVEL item wherever there
                        // is one to go back to: a nested list that opens a
                        // piece would restart its own numbering.
                        if item.level > 0, let parent = run.lastIndex(where: { $0.level <= 0 }), parent > 0 {
                            closeRun(keepingFrom: parent)
                        } else {
                            closeRun()
                        }
                    }
                    run.append(item)
                    runRows.append(height + gap)
                    runHeight += height + gap
                    runChars += chars
                    continue
                }
                closeRun()
                let spans = item.spans.isEmpty ? [.plain(item.text)] : item.spans
                let parts = sentencePieces(spans, fontSize: budget.bodyFontSize,
                                            width: budget.width - ProsePlanner.listItemIndent(item), gap: budget.blockGap)
                let head = MarkdownText.ListItem(
                    level: item.level,
                    text: parts[0].map(\.text).joined(),
                    isTask: item.isTask,
                    isDone: item.isDone,
                    spans: parts[0]
                )
                pieces.append(Piece(ordered
                    ? .orderedList(items: [head], start: runStart)
                    : .bulletList(items: [head])))
                if item.level <= 0 { runStart += 1 }
                for part in parts.dropFirst() {
                    pieces.append(Piece(.paragraph(text: part.map(\.text).joined(), spans: part)))
                }
            }
            closeRun()
            // A list run that continues into the next list piece butts
            // against it — no block gap between the two.
            pieces = pieces.enumerated().map { index, piece in
                var joined = piece.joined
                if index > 0, isRun(pieces[index - 1]), isRun(piece) { joined.insert(.top) }
                if index + 1 < pieces.count, isRun(piece), isRun(pieces[index + 1]) { joined.insert(.bottom) }
                return Piece(piece.block, joined: joined)
            }
            return pieces
        }

        /// Spans cut at sentence boundaries into pieces that each fit the
        /// budget — measured by HEIGHT, not by a character count, because
        /// the same 3,000 characters is a column of Latin text and three
        /// columns of CJK.
        ///
        /// Only the CUT edges are trimmed: the first piece keeps the
        /// paragraph's leading whitespace and the last its trailing, and no
        /// piece in between opens or closes on a blank line.
        private func sentencePieces(
            _ spans: [MarkdownText.StyledSpan],
            fontSize: CGFloat,
            width: CGFloat,
            gap: CGFloat = 0
        ) -> [[MarkdownText.StyledSpan]] {
            // The line counter walks the text ONCE: each candidate piece is
            // the previous one plus one sentence, so only the sentence is
            // counted again.
            var counter = ProsePlanner.LineCounter(width: width)
            var counted = 0
            func measure(upTo end: Int) -> CGFloat {
                counter.add(MarkdownText.subspans(spans, range: NSRange(location: counted, length: end - counted)), fontSize: fontSize)
                counted = end
                return budget.safety * (CGFloat(counter.count) * budget.lineHeight(at: fontSize)
                    + CGFloat(max(0, counter.count - 1)) * budget.lineSpacing + gap)
            }
            func restart(from offset: Int) {
                counter = ProsePlanner.LineCounter(width: width)
                counted = offset
            }

            let text = spans.map(\.text).joined()
            let length = text.utf16.count
            guard measure(upTo: length) > budget.maxPoints || length > budget.maxChars else { return [spans] }

            // A cut may only land where a sentence starts. The chunker has
            // already word-split a sentence longer than the cap, so every
            // start is reachable from the previous one.
            let cuts = SentenceChunker.sentencePieces(in: text, maxChars: pieceMaxChars)
                .map(\.offset)
                .filter { $0 > 0 }
                .sorted()
            var ranges: [NSRange] = []
            var start = 0
            var previousCut = 0
            restart(from: 0)
            // The sentence that ends at each cut: when it does not fit
            // after the sentences already collected, the piece closes
            // before it.
            for cut in cuts {
                let fits = cut - start <= budget.maxChars && measure(upTo: cut) <= budget.maxPoints
                if !fits {
                    if previousCut > start {
                        ranges.append(NSRange(location: start, length: previousCut - start))
                        start = previousCut
                    }
                    // The one sentence that closed the piece, on its own.
                    restart(from: start)
                    // Word-split by the chunker, still too tall: cut where
                    // the height says, even mid-word. Otherwise the sentence
                    // stays put — it OPENS the next piece; it is not
                    // skipped. (The first run of this loop dropped it: one
                    // sentence gone at every cut, found by the word count.)
                    if measure(upTo: cut) > budget.maxPoints {
                        ranges += hardRanges(spans, text: text, from: start, to: cut, fontSize: fontSize, width: width, gap: gap)
                        start = cut
                        restart(from: cut)
                    }
                }
                previousCut = cut
            }
            let rest = NSRange(location: start, length: length - start)
            if rest.length > 0 {
                if rest.length > budget.maxChars || measure(upTo: length) > budget.maxPoints {
                    ranges += hardRanges(spans, text: text, from: start, to: length, fontSize: fontSize, width: width, gap: gap)
                } else {
                    ranges.append(rest)
                }
            }

            let pieces = ranges.enumerated().map { index, range in
                ProsePlanner.edgeTrimmed(
                    MarkdownText.subspans(spans, range: range),
                    leading: index > 0,
                    trailing: index < ranges.count - 1
                )
            }.filter { !$0.isEmpty }
            // A piece with nothing in it (a paragraph that opens on
            // screens of blank lines) is not a paragraph.
            return pieces.isEmpty ? [spans] : pieces
        }

        /// A stretch with no usable sentence boundary that is still too
        /// tall: the longest prefix that fits, then the next — backing off
        /// to a word end where there is one. A cut through a word is ugly;
        /// a passage that never renders is the bug.
        private func hardRanges(
            _ spans: [MarkdownText.StyledSpan],
            text: String,
            from start: Int,
            to end: Int,
            fontSize: CGFloat,
            width: CGFloat,
            gap: CGFloat
        ) -> [NSRange] {
            func fits(_ range: NSRange) -> Bool {
                budget.safety * (ProsePlanner.textHeight(
                    MarkdownText.subspans(spans, range: range),
                    fontSize: fontSize, width: width, budget: budget
                ) + gap) <= budget.maxPoints
            }
            let units = Array(text.utf16)
            var ranges: [NSRange] = []
            var pieceStart = start
            while pieceStart < end {
                let rest = NSRange(location: pieceStart, length: end - pieceStart)
                if fits(rest) {
                    ranges.append(rest)
                    break
                }
                // Binary search: the longest prefix that fits. (A single
                // unit always "fits" as far as the search is concerned, so
                // the loop always advances.)
                var low = 1
                var high = rest.length - 1
                while low < high {
                    let mid = (low + high + 1) / 2
                    if fits(NSRange(location: pieceStart, length: mid)) {
                        low = mid
                    } else {
                        high = mid - 1
                    }
                }
                var length = low
                // Back off to the last word end in the back half of the piece.
                var index = pieceStart + length - 1
                while index > pieceStart + length / 2 {
                    if units[index] == 32 || units[index] == 10 {
                        length = index + 1 - pieceStart
                        break
                    }
                    index -= 1
                }
                ranges.append(NSRange(location: pieceStart, length: length))
                pieceStart += length
            }
            return ranges
        }
    }

    /// Whitespace off one or both ends of a span list. A picture or a
    /// formula is never trimmed away.
    static func edgeTrimmed(
        _ spans: [MarkdownText.StyledSpan],
        leading: Bool,
        trailing: Bool
    ) -> [MarkdownText.StyledSpan] {
        var out = spans
        func isBlank(_ span: MarkdownText.StyledSpan) -> Bool {
            !span.isImage && !span.isMath && span.text.allSatisfy(\.isWhitespace)
        }
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        if leading {
            while let first = out.first, isBlank(first) { out.removeFirst() }
            if !out.isEmpty, !out[0].isImage, !out[0].isMath {
                out[0].text = String(out[0].text.drop(while: isSpace))
            }
        }
        if trailing {
            while let last = out.last, isBlank(last) { out.removeLast() }
            if !out.isEmpty, !out[out.count - 1].isImage, !out[out.count - 1].isMath {
                out[out.count - 1].text = String(out[out.count - 1].text.reversed().drop(while: isSpace).reversed())
            }
        }
        return out.filter { $0.isImage || !$0.text.isEmpty }
    }
}
