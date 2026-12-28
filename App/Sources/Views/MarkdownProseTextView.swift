import SwiftUI
import UIKit
import SpeechLogic

/// The preview's PROSE, rendered through native text views.
///
/// Why: SwiftUI's `.textSelection(.enabled)` gives the reader Copy and
/// nothing else — there is NO hook for adding "Read from here" to the
/// selection menu (the preview has no menu-customisation API at all). A
/// UITextView has one: the iOS 16+ edit-menu delegate, the same hook the
/// editor uses. So the prose of a rendered note is drawn by UITextView, and
/// the reader gets Copy, Look Up, Translate AND "Read from here" in one
/// native menu.
///
/// The content is IDENTICAL by construction: the blocks come from the same
/// `MarkdownText` AST the SwiftUI preview renders, and the spans carry the
/// same flags (bold / italic / code / strike / link / maths), so the
/// emphasis on screen is the emphasis the AST resolved — never a second
/// regex pass over the markdown.
///
/// What stays on the SwiftUI path (and why):
///  * block quotes — their vertical rule is drawn by the SwiftUI layout,
///    and a text view has no paragraph border;
///  * code blocks, tables, images, dividers and display maths — they are
///    not prose, and UITextView cannot lay them out;
///  * a paragraph or list item that carries an INLINE image — the picture
///    is a SwiftUI view, so the whole block stays there.
///
/// Those surfaces keep Copy (the UIMenuController fix in MarkdownEditorView
/// is what restored it) but do not offer "Read from here".
struct MarkdownProseTextView: UIViewRepresentable {

    /// The prose pieces, in reading order. One group = one text view. Each
    /// piece names the edges it shares with its neighbours — the halves of
    /// a paragraph, heading or list that was cut to fit meet here with a
    /// line break's worth of room, not a paragraph gap.
    let pieces: [ProsePlanner.Piece]
    /// The note's SPEECH text — what the engine will read. "Read from here"
    /// maps the selection onto it (see `SelectionOffsetMapper`).
    let speechText: String
    /// The reading-view metrics (fonts, spacing, colours) — the same
    /// numbers the SwiftUI preview uses, so the two agree.
    let style: MarkdownProseStyle
    /// The accent colour, resolved from the environment (links, maths and
    /// task checkboxes).
    let accent: UIColor
    /// The reader picked "Read from here" — the argument is a UTF-16 offset
    /// into `speechText`.
    var onReadFromHere: ((Int) -> Void)? = nil
    /// A link in the prose was tapped.
    var onOpenURL: ((URL) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        // The preview's own padding (the VStack's 16pt) is the gutter; a
        // text view adds its own by default, which would double it.
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        // The container must NOT follow the view's own width: SwiftUI asks
        // for the height BEFORE the view has its final frame, so a
        // container that tracks the view would be measured at the PREVIOUS
        // width (or zero) and the last line would be clipped. The width is
        // set explicitly in `sizeThatFits` instead — the proposal SwiftUI
        // hands over IS the width the view will get.
        tv.textContainer.widthTracksTextView = false
        tv.adjustsFontForContentSizeCategory = false
        tv.dataDetectorTypes = []
        let document = Self.buildDocument(pieces: pieces, style: style, accent: accent)
        context.coordinator.document = document
        context.coordinator.lastPieces = pieces
        context.coordinator.lastStyle = style
        context.coordinator.lastAccent = accent
        context.coordinator.invalidateMeasurement()
        tv.attributedText = document.attributed
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        // The coordinator holds the CURRENT view: the edit-menu hook asks it
        // whether playback may start, and that answer depends on live state
        // (the speech text, the callbacks) the coordinator cannot see.
        context.coordinator.parent = self
        // Rebuild only when the CONTENT, the metrics or the accent changed —
        // the body re-renders on every theme tick, and rebuilding the
        // attributed string each time is wasted work.
        if context.coordinator.lastPieces != pieces
            || context.coordinator.lastStyle != style
            || context.coordinator.lastAccent != accent {
            let document = Self.buildDocument(pieces: pieces, style: style, accent: accent)
            context.coordinator.document = document
            context.coordinator.lastPieces = pieces
            context.coordinator.lastStyle = style
            context.coordinator.lastAccent = accent
            // New content — the cached height belongs to the old text.
            context.coordinator.invalidateMeasurement()
            // A new attributed string drops the selection — the reader's
            // highlighted passage vanished on a theme change, which reads as
            // "the selection is broken". The range is kept and restored.
            let kept = uiView.selectedRange
            uiView.attributedText = document.attributed
            let length = document.attributed.length
            let lower = min(kept.location, length)
            let upper = min(lower + kept.length, length)
            uiView.selectedRange = NSRange(location: lower, length: upper - lower)
        }
    }

    /// The text view reports its own height — SwiftUI asks, the layout
    /// manager answers. The text container is sized explicitly first: the
    /// view's own width is still the PREVIOUS one when SwiftUI asks, and a
    /// height measured for the wrong line length clips the last line.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let coordinator = context.coordinator
        // The measurement is CACHED per width. Measuring means laying the
        // text out in TextKit, and SwiftUI asks for the size on every
        // layout pass — so without the cache every layout pass (a chrome
        // toggle, a rotation, an image landing, a theme tick) laid the
        // text view's whole content out again. The cache is dropped when
        // the content, the metrics or the accent change.
        if coordinator.measuredHeight > 0, abs(coordinator.measuredWidth - width) < 0.5 {
            return CGSize(width: width, height: coordinator.measuredHeight)
        }
        let container = uiView.textContainer
        // Measure with an unbounded height: the container's height would
        // otherwise clip the layout and the last line would be missing from
        // the measurement.
        container.size = CGSize(width: width, height: 100_000)
        // TextKit 2 lays out asynchronously: reading usedRect before the
        // layout pass completes returns a PARTIAL rect, SwiftUI clips the
        // view to it, and the piece renders blank — the device report
        // "some text is missing in portrait" (portrait creates the most
        // pieces in one frame, so it lost the race the most). ensureLayout
        // makes the pass synchronous; after a rotation the cache is
        // re-measured at the new width anyway.
        uiView.layoutManager.ensureLayout(for: container)
        let used = uiView.layoutManager.usedRect(for: container)
        // One point of slack: the layout manager's used rect and the view's
        // own line breaking can disagree by a fraction of a point, and a
        // clipped descender is visible.
        let height = max(ceil(used.height) + 1, 1)
        // Then shrink the container back to the text's own height: a text
        // view whose container is 100,000 points tall reports a 100,000
        // point content size, and that leaks into the selection and the
        // scroll geometry.
        container.size = CGSize(width: width, height: height)
        coordinator.measuredWidth = width
        coordinator.measuredHeight = height
        return CGSize(width: width, height: height)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MarkdownProseTextView
        var document = ProseDocument.empty
        var lastPieces: [ProsePlanner.Piece] = []
        var lastStyle: MarkdownProseStyle = MarkdownProseStyle()
        /// The accent the current document was built with — the theme can
        /// change it under the preview, and the links/maths are tinted.
        var lastAccent: UIColor = .label
        /// The last measured height and the width it was measured at. The
        /// measurement is a full TextKit layout, so it is done once per
        /// width and reused until the content changes.
        var measuredWidth: CGFloat = 0
        var measuredHeight: CGFloat = 0

        init(_ parent: MarkdownProseTextView) { self.parent = parent }

        /// The cached height belongs to the old content — drop it.
        func invalidateMeasurement() {
            measuredWidth = 0
            measuredHeight = 0
        }

        /// "Read from here" rides the SAME native edit menu as Copy — the
        /// item is APPENDED to the system's suggested actions, never
        /// replacing them.
        ///
        /// The item is ALWAYS there when the surface offers it, greyed out
        /// when the selection cannot be mapped onto the speech text. It used
        /// to VANISH in that case, and a menu item that appears and
        /// disappears reads as "the selection is broken" — the same lesson
        /// the editor's selection menu learned.
        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let onRead = parent.onReadFromHere else {
                return UIMenu(title: "", children: suggestedActions)
            }
            let offset = speechOffset(forUTF16: range.location)
            let action = UIAction(
                title: String(localized: "Read from here"),
                image: UIImage(systemName: "play.circle"),
                attributes: offset == nil ? [.disabled] : []
            ) { _ in
                guard let offset else { return }
                onRead(offset)
            }
            return UIMenu(title: "", children: suggestedActions + [action])
        }

        /// A link in the prose was tapped — the preview opens it in its own
        /// Safari sheet, exactly like the SwiftUI-rendered links.
        func textView(
            _ textView: UITextView,
            shouldInteractWith url: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            if interaction == .invokeDefaultAction {
                parent.onOpenURL?(url)
                return false
            }
            return true
        }

        /// The selection's offset in the SPEECH text: the block it sits in
        /// is located in the speech text, and the offset inside the block
        /// is added to it.
        private func speechOffset(forUTF16 offset: Int) -> Int? {
            guard let entry = document.block(atUTF16: offset) else { return nil }
            let intra = offset - entry.range.location
            return SelectionOffsetMapper.speechOffset(
                blockText: entry.spoken,
                blockOffset: max(0, min(intra, entry.spoken.utf16.count)),
                speechText: parent.speechText
            )
        }
    }

    // MARK: - Building the document

    /// The built prose: the attributed string plus the map from the
    /// rendered characters back to the blocks they came from.
    struct ProseDocument {
        let attributed: NSAttributedString
        /// One entry per rendered block: the range it occupies and the text
        /// the ENGINE reads for it (maths as words, not glyphs).
        let blocks: [(range: NSRange, spoken: String)]

        static let empty = ProseDocument(attributed: NSAttributedString(), blocks: [])

        /// The block a UTF-16 offset falls in. An offset at the very end of
        /// the last block belongs to that block (the caret sits after its
        /// last character).
        func block(atUTF16 offset: Int) -> (range: NSRange, spoken: String)? {
            for entry in blocks {
                if NSLocationInRange(offset, entry.range) { return entry }
            }
            if let last = blocks.last,
               offset == last.range.location + last.range.length {
                return last
            }
            return nil
        }
    }

    /// One rendered paragraph: its marker (a list bullet, a task box), the
    /// spans, the base font, the colour and the paragraph style.
    private struct Paragraph {
        var prefix: String = ""
        var prefixColor: UIColor = .secondaryLabel
        var spans: [MarkdownText.StyledSpan] = []
        var font: UIFont
        var color: UIColor = .label
        var style: NSMutableParagraphStyle
    }

    static func buildDocument(
        pieces: [ProsePlanner.Piece],
        style: MarkdownProseStyle,
        accent: UIColor
    ) -> ProseDocument {
        let result = NSMutableAttributedString()
        var entries: [(range: NSRange, spoken: String)] = []
        for piece in pieces {
            for paragraph in paragraphs(for: piece, style: style, accent: accent) {
                let start = result.length
                // The marker rides the paragraph's own style, so the hanging
                // indent and the tab stop apply to it too.
                if !paragraph.prefix.isEmpty {
                    result.append(NSAttributedString(
                        string: paragraph.prefix,
                        attributes: [
                            .font: paragraph.font,
                            .foregroundColor: paragraph.prefixColor,
                            .paragraphStyle: paragraph.style
                        ]
                    ))
                }
                appendSpans(
                    paragraph.spans,
                    to: result,
                    baseFont: paragraph.font,
                    color: paragraph.color,
                    accent: accent,
                    paragraphStyle: paragraph.style
                )
                // The PARAGRAPH BREAK. Without it every block and every
                // list item is ONE TextKit paragraph: only the FIRST
                // block's paragraph style would apply to the whole note
                // (so the block gaps, the line spacing and the list
                // indents all came from one heading), and the blocks ran
                // together on a single line — the v1.8.3 device report
                // "the text collapses on itself" and "the numbering does
                // not show". One newline per paragraph is what makes each
                // block its own paragraph again.
                //
                // The newline carries the paragraph's own style, so the
                // break belongs to the paragraph it ends.
                result.append(NSAttributedString(
                    string: "\n",
                    attributes: [
                        .font: paragraph.font,
                        .paragraphStyle: paragraph.style
                    ]
                ))
                // The range INCLUDES the newline: a selection that ends on
                // the break still belongs to the block it closes, and the
                // offset mapper clamps it to the block's own text.
                let range = NSRange(location: start, length: result.length - start)
                entries.append((range: range, spoken: spokenText(for: paragraph)))
            }
        }
        return ProseDocument(attributed: result, blocks: entries)
    }

    /// The paragraphs of one piece. A list contributes one paragraph per
    /// item; every other piece contributes one.
    ///
    /// The piece's joins set the clearances at its edges: a piece that
    /// continues the one above opens with no space before it, and one that
    /// continues into the next closes with no paragraph gap after it. The
    /// paragraph break is still there — it is what keeps each piece its own
    /// TextKit paragraph, so a selection never straddles two — it just costs
    /// what a line break costs.
    private static func paragraphs(
        for piece: ProsePlanner.Piece,
        style: MarkdownProseStyle,
        accent: UIColor
    ) -> [Paragraph] {
        let bodyFont = UIFont.systemFont(ofSize: style.bodyFontSize)
        let continuesUp = piece.joined.contains(.top)
        let continuesDown = piece.joined.contains(.bottom)
        switch piece.block {
        case .heading(let level, _, let spans):
            var paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.paragraphSpacingBefore = continuesUp ? 0
                : (level <= 2 ? style.headingTopLevel1 : style.headingTopLevel3Plus)
            paragraphStyle.paragraphSpacing = continuesDown ? 0 : style.headingBottom
            return [Paragraph(
                spans: spans,
                font: headingFont(level: level, style: style),
                style: paragraphStyle
            )]
        case .paragraph(_, let spans):
            var paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.paragraphSpacing = continuesDown ? 0 : style.blockGap
            paragraphStyle.lineSpacing = style.lineSpacing
            return [Paragraph(spans: spans, font: bodyFont, style: paragraphStyle)]
        case .bulletList(let items):
            return listParagraphs(
                items: items,
                markers: MarkdownText.bulletListMarkers(for: items),
                style: style,
                accent: accent,
                continuesDown: continuesDown
            )
        case .orderedList(let items, let start):
            return listParagraphs(
                items: items,
                markers: MarkdownText.orderedListMarkers(for: items, start: start),
                style: style,
                accent: accent,
                continuesDown: continuesDown
            )
        default:
            return []
        }
    }

    /// One paragraph per list item. The marker hangs in the margin: the
    /// first line starts at the item's indent, the wrapped lines at the
    /// marker's column — the SwiftUI list's exact shape.
    private static func listParagraphs(
        items: [MarkdownText.ListItem],
        markers: [String],
        style: MarkdownProseStyle,
        accent: UIColor,
        continuesDown: Bool
    ) -> [Paragraph] {
        let bodyFont = UIFont.systemFont(ofSize: style.bodyFontSize)
        // The marker column is decided by the WIDEST marker in this list
        // (a task item wears a checkbox glyph, which is wider than any
        // number). A fixed 20pt column broke the moment the list reached
        // "10." — the marker was wider than the tab stop, so the text
        // jumped past the hanging indent and the numbers stopped lining
        // up ("the numbering does not show", v1.8.3 device report).
        let markerTexts = items.enumerated().map { index, item -> String in
            if item.isTask { return item.isDone ? "☑" : "☐" }
            return index < markers.count ? markers[index] : "•"
        }
        let widestMarker = markerTexts.map { width(of: $0, font: bodyFont) }.max() ?? 0
        // 20pt is the column a single-digit list has always had; a wider
        // marker only ever widens it.
        let markerColumn = max(20, ceil(widestMarker) + 8)
        return items.enumerated().map { index, item in
            var paragraphStyle = NSMutableParagraphStyle()
            let indent = CGFloat(item.level) * 16
            let textColumn = indent + markerColumn
            paragraphStyle.firstLineHeadIndent = indent
            paragraphStyle.headIndent = textColumn
            paragraphStyle.tabStops = [NSTextTab(textAlignment: .left, location: textColumn)]
            paragraphStyle.lineSpacing = style.lineSpacing
            // Between rows the list's own gap; after the LAST row the
            // block gap the SwiftUI list carries as its bottom padding —
            // unless the list runs on into the next piece, when the last
            // row is simply followed by another row.
            paragraphStyle.paragraphSpacing = index == items.count - 1
                ? (continuesDown ? style.listRowSpacing : style.blockGap)
                : style.listRowSpacing
            let prefix: String
            var prefixColor = UIColor.secondaryLabel
            if item.isTask {
                prefix = (item.isDone ? "☑\t" : "☐\t")
                prefixColor = accent
            } else {
                let marker = index < markers.count ? markers[index] : "•"
                prefix = marker + "\t"
            }
            return Paragraph(
                prefix: prefix,
                prefixColor: prefixColor,
                spans: item.spans.isEmpty ? [.plain(item.text)] : item.spans,
                font: bodyFont,
                color: item.isDone ? .secondaryLabel : .label,
                style: paragraphStyle
            )
        }
    }

    /// The rendered width of a string in a font — the marker column is
    /// measured, not guessed.
    private static func width(of text: String, font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// One styled span → attributed text. The flags come from the AST, so
    /// the emphasis is the SAME emphasis the SwiftUI preview shows.
    private static func appendSpans(
        _ spans: [MarkdownText.StyledSpan],
        to result: NSMutableAttributedString,
        baseFont: UIFont,
        color: UIColor,
        accent: UIColor,
        paragraphStyle: NSParagraphStyle
    ) {
        for span in spans {
            if span.math != nil {
                // A formula is typeset in the maths face and tinted — what
                // tells the reader "this is a formula", not a stray Greek
                // letter in the prose.
                //
                // The serif face comes from the font DESCRIPTOR:
                // `UIFont.systemFont(ofSize:weight:)` has no design
                // parameter, so the serif variant is asked for by name.
                let size = baseFont.pointSize * 1.02
                let system = UIFont.systemFont(ofSize: size)
                let descriptor = system.fontDescriptor.withDesign(.serif) ?? system.fontDescriptor
                let font = UIFont(descriptor: descriptor, size: size)
                result.append(NSAttributedString(string: span.text, attributes: [
                    .font: font,
                    .foregroundColor: accent,
                    .paragraphStyle: paragraphStyle
                ]))
                continue
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: spanFont(for: span, base: baseFont),
                .foregroundColor: color,
                // The paragraph style rides EVERY run, not only the marker:
                // TextKit takes a paragraph's style from its first
                // character, and a block whose first character is prose
                // (every heading and paragraph) would otherwise fall back
                // to the DEFAULT style — no block gap, no line spacing.
                .paragraphStyle: paragraphStyle
            ]
            if span.strike {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let urlString = span.linkURL, let url = URL(string: urlString) {
                attributes[.link] = url
                attributes[.foregroundColor] = accent
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            result.append(NSAttributedString(string: span.text, attributes: attributes))
        }
    }

    /// The font of one span: the block's font, plus the span's own bold /
    /// italic. A code span is monospaced at the CALL OUT size — the SwiftUI
    /// preview's rule, so inline code keeps its own scale.
    private static func spanFont(for span: MarkdownText.StyledSpan, base: UIFont) -> UIFont {
        if span.code {
            return UIFont.monospacedSystemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .callout).pointSize,
                weight: span.bold ? .bold : .regular
            )
        }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if span.bold { traits.insert(.traitBold) }
        if span.italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty,
              let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else {
            return base
        }
        return UIFont(descriptor: descriptor, size: base.pointSize)
    }

    /// The block's text as the ENGINE reads it (maths as words). The
    /// mapping onto the speech text needs this form — the reader sees "β",
    /// the voice says "beta".
    private static func spokenText(for paragraph: Paragraph) -> String {
        paragraph.spans.map(\.spoken).joined()
    }

    /// Headings follow the reader's text-size multiplier like body text
    /// does — the same table the SwiftUI preview uses.
    static func headingFont(level: Int, style: MarkdownProseStyle) -> UIFont {
        let scale = style.headingScale
        switch level {
        case 1:
            return UIFont.systemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .largeTitle).pointSize * scale,
                weight: .bold
            )
        case 2:
            return UIFont.systemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .title1).pointSize * scale,
                weight: .semibold
            )
        case 3:
            return UIFont.systemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .title2).pointSize * scale,
                weight: .semibold
            )
        case 4:
            return UIFont.systemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .headline).pointSize * scale,
                weight: .semibold
            )
        default:
            return UIFont.systemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize * scale,
                weight: .semibold
            )
        }
    }
}

/// The reading-view metrics the prose text view draws with — the same
/// numbers `MarkdownPreviewView` uses for the SwiftUI blocks, so the two
/// agree on sizes and spacing.
struct MarkdownProseStyle: Equatable {
    /// The body size (Dynamic Type × the reader's text-size setting).
    var bodyFontSize: CGFloat = 17
    /// The heading scale (the reader's text-size setting).
    var headingScale: CGFloat = 1
    /// Line spacing inside paragraphs.
    var lineSpacing: CGFloat = 6
    /// The gap between blocks.
    var blockGap: CGFloat = 16
    /// The gap between list rows.
    var listRowSpacing: CGFloat = 9
    /// The clearance under a heading.
    var headingBottom: CGFloat = 9
    /// The clearance above a level 1-2 heading.
    var headingTopLevel1: CGFloat = 20
    /// The clearance above a level 3+ heading.
    var headingTopLevel3Plus: CGFloat = 16
}
