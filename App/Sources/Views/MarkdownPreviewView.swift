import SwiftUI
import SafariServices
import SpeechLogic
import UIKit

/// Block-rendered markdown reading view.
///
/// Renders `MarkdownText.blocks` output: headings, nested lists with task
/// checkboxes, blockquotes, code blocks (with language label), tables,
/// thematic breaks, and paragraphs split into text / image / link runs from
/// the paragraph's own AST spans (`MarkdownText.runs(from:)`). Local
/// `speechnotes://note-image/…` targets resolve through `NoteImageStore`
/// (thumbnails for big images); remote URLs render via `CachedImage`'s
/// read-through cache. Links open in an in-app Safari sheet.
struct MarkdownPreviewView: View {
    let markdown: String
    /// The note's SPEECH text — what the engine will read. "Read from here"
    /// (the native selection menu on the prose) maps the selection onto it.
    var speechText: String = ""
    /// The reader picked "Read from here" — the argument is a UTF-16 offset
    /// into `speechText`.
    var onReadFromHere: ((Int) -> Void)? = nil

    @State private var safariURL: URL?
    @State private var zoomedImage: (url: URL, alt: String)?
    @Environment(\.noteId) private var envNoteId
    @Environment(\.isEInk) private var isEInk
    @Environment(\.displayScale) private var displayScale
    // The accent comes from the THEME, not from `\.accentColor`: the
    // SwiftUI environment key for the accent is `package`-level in the
    // iOS 26 SDK (not public API), so it cannot be read from the app
    // target. `theme.accentColor` is the same value the root view sets
    // with `.accentColor(theme.accentColor)`.
    @EnvironmentObject private var theme: AppTheme

    // MARK: - Spacing (user-tunable in Appearance → Reading View)

    /// Line spacing inside paragraphs and quotes — base × user multiplier.
    private var lineSpacing: CGFloat { ReaderSpacing.paragraphLine * theme.readerLineSpacing }
    private var quoteLineSpacing: CGFloat { ReaderSpacing.quoteLine * theme.readerLineSpacing }

    /// Vertical gap between blocks.
    private var blockGap: CGFloat { ReaderSpacing.blockGap * theme.readerBlockSpacing }

    /// Gap between list rows; clearance under/over headings.
    private var listRowSpacing: CGFloat { ReaderSpacing.listRow * theme.readerBlockSpacing }
    private var headingBottom: CGFloat { ReaderSpacing.headingBottom * theme.readerBlockSpacing }

    /// Table row height + cell padding (its own multiplier — tables need more
    /// air than prose before they stop looking cramped).
    private var tableRowSpacing: CGFloat { ReaderSpacing.tableRow * theme.readerTableSpacing }
    private var tableCellPadding: CGFloat { ReaderSpacing.tableCell * theme.readerTableSpacing }

    /// The parsed note and its RENDER PLAN, parsed ONCE per markdown
    /// change and then read by every later evaluation.
    ///
    /// A REFERENCE type on purpose: the first evaluation that meets a new
    /// `markdown` fills it in — synchronously, so the note is on screen at
    /// the end of that frame — and `refreshCaches` and every later body
    /// read the same plan. That is ONE parse per change (the build before
    /// this round parsed once in the body and again in
    /// `refreshCaches`).
    ///
    /// It stays synchronous. The build that parsed this on a detached task
    /// behind a "Preparing…" placeholder came back from the device as a
    /// preview that stayed on the placeholder and an app that lagged all
    /// over; nothing about getting text on screen depends on a background
    /// task landing any more.
    ///
    /// The plan has two layers. The BLOCKS are the parse. The ITEMS are the
    /// grouping — which blocks share a native text view, and where a block
    /// too tall for one view is cut — and that follows the BUDGET: the
    /// column's width, the text size, the spacing. So a rotation or a text
    /// size change re-groups the same parse; it never parses again.
    @State private var plan = RenderPlan()
    /// The width of the content column, measured by the background probe on
    /// the content (never by a view that could be pushed wider by a table —
    /// see `tableView`). Zero until the first layout pass.
    @State private var columnWidth: CGFloat = 0
    /// Local image target → pre-resolved on-disk URL, built off-main so the
    /// first render never does thumbnail I/O inside the view body.
    @State private var resolvedImages: [String: URL] = [:]

    private final class RenderPlan {
        /// The markdown the plan was built from — nil until the first parse.
        var source: String?
        var blocks: [MarkdownText.MarkdownBlock] = []
        var imageTargets: [String] = []
        /// The budget `items` were grouped under — nil until grouped.
        var budget: ProsePlanner.Budget?
        var items: [ProsePlanner.Item] = []
    }

    /// The items the body draws. A new `markdown` is parsed HERE, once;
    /// every later evaluation for the same markdown reads the plan, and
    /// re-groups it only when the budget moved.
    private var items: [ProsePlanner.Item] {
        if plan.source != markdown {
            plan.source = markdown
            plan.blocks = MarkdownText.blocks(markdown)
            plan.imageTargets = Self.collectImageTargets(from: plan.blocks)
            plan.budget = nil
        }
        let budget = proseBudget
        if plan.budget != budget {
            plan.items = ProsePlanner.plan(plan.blocks, budget: budget)
            plan.budget = budget
        }
        return plan.items
    }

    private var parsedNoteId: UUID { envNoteId ?? UUID() }

    /// Body font follows Dynamic Type (pre-bisect behavior) scaled by the
    /// user's reading-size setting — not a hard-coded 17pt.
    private var bodyFontSize: CGFloat {
        UIFont.preferredFont(forTextStyle: .body).pointSize * theme.previewTextScale
    }

    var body: some View {
        ScrollView {
            // A PLAIN stack — the structure every build before this round
            // rendered notes with: everything is built once, up front, and
            // stays put. The build that swapped this for a lazy stack came
            // back from the device as "text selection in notes … worse than
            // the previous build" and "the app has become painfully slow
            // and laggy"; a plain stack is what is known to work.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .prose(let group):
                        proseView(group)
                    case .block(let block, let joined):
                        blockView(block, joined: joined)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Reading text scale (user-controlled in Appearance settings).
            // Multiply only Text-bearing content — code is monospaced already.
            .font(.system(size: bodyFontSize))
            // The column the prose is laid out in, for the budget. Measured
            // by a BACKGROUND child of the full-width frame: a background is
            // laid out at the size of the view it hangs off and never
            // influences it, so a wide table cannot feed a wider width back
            // into the plan (the loop the table probe once closed).
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { columnWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { columnWidth = $0 }
                }
            }
        }
        // The note should not drift once you open it: vertical bounce is off
        // entirely (user request — "once I open [a note] it's too easy to
        // move, make it static"). Scrolling still works; a short note sits
        // fixed at rest and a long one stops dead at its ends instead of
        // rubber-banding past them. The pre-v1.6.0 `.basedOnSize` compromise
        // still let a note drift, so it's gone.
        .scrollBounceBehavior(.basedOnSize, axes: [])
        .onAppear { refreshCaches() }
        .onChange(of: markdown) { _ in refreshCaches() }
        .sheet(item: $safariURL) { url in
            SafariSheet(url: url)
                .ignoresSafeArea()
        }
        .sheet(isPresented: Binding(
            get: { zoomedImage != nil },
            set: { if !$0 { zoomedImage = nil } }
        )) {
            if let image = zoomedImage {
                ZoomableImageView(url: image.url, alt: image.alt)
                    .ignoresSafeArea()
            }
        }
    }

    /// Resolve the note's images — once per markdown change, and once per
    /// appearance. The plan itself is `items`'s to parse, once; this only
    /// reads its image targets. (`_ = items` and not a bare read of the
    /// plan: a refresh that arrives before any evaluation for the new
    /// markdown must still see the NEW note's images.)
    private func refreshCaches() {
        _ = items
        let targets = plan.imageTargets
        let noteId = parsedNoteId
        let realNoteId = envNoteId
        resolveImages(targets, noteId: noteId, realNoteId: realNoteId)
    }

    /// The image targets of the note, resolved off the main thread, and
    /// the web images indexed against the note.
    private func resolveImages(_ targets: [String], noteId: UUID, realNoteId: UUID?) {
        let remoteTargets = targets.filter { NoteImageStore.parseLocalTarget($0) == nil }
        Task.detached(priority: .userInitiated) {
            var map: [String: URL] = [:]
            for target in targets where NoteImageStore.parseLocalTarget(target) != nil {
                if let url = NoteImageStore.thumbnailURL(for: target, noteId: noteId)
                    ?? NoteImageStore.resolveLocalURL(target, noteId: noteId) {
                    map[target] = url
                }
            }
            await MainActor.run { resolvedImages = map }
            // Index which web images THIS note shows — Storage's per-note
            // deletion and the recycle bin's purge both key off this. Only
            // for a real note identity (the preview's fallback UUID must not
            // litter the index).
            if let realId = realNoteId {
                // The same filter the fetcher applies (https only), so the
                // index holds exactly what `remoteImageURLs(in:)` enumerates
                // and what `removeImages(for:)` can later delete.
                //
                // `flexibleURL` takes an `allowHTTP:` flag, so it cannot be
                // passed as a bare function reference any more — the call
                // says "https only" explicitly, which is what the filter
                // below wanted anyway.
                let urls = remoteTargets.compactMap { RemoteImageStore.flexibleURL($0, allowHTTP: false) }
                    .filter { $0.scheme?.lowercased() == "https" }
                RemoteImageStore.record(urls: urls, noteId: realId)
            }
        }
    }

    /// Every image target in the note, local AND web.
    ///
    /// It used to filter to local targets here, which made
    /// `remoteTargets` (the web-image index Storage's per-note deletion and
    /// the recycle bin's purge key off) permanently EMPTY — a web image was
    /// never registered against its note, so deleting that note left its
    /// bytes in the gallery. The local resolution loop below filters for
    /// itself now.
    private static func collectImageTargets(from blocks: [MarkdownText.MarkdownBlock]) -> [String] {
        var out: [String] = []
        for block in blocks {
            switch block {
            case .image(_, let url):
                out.append(url)
            case .paragraph(_, let spans):
                // The block's spans, not a re-parse of the plain text — same
                // reason the paragraph renderer uses them.
                for run in MarkdownText.runs(from: spans) {
                    if case .image(_, let url) = run { out.append(url) }
                }
            case .bulletList(let items), .orderedList(let items, _):
                for item in items {
                    for run in MarkdownText.runs(from: item.spans) {
                        if case .image(_, let url) = run { out.append(url) }
                    }
                }
            default: break
            }
        }
        return out
    }

    // MARK: - Blocks

    // MARK: - The budget

    /// What one piece of the preview may cost, in the planner's terms: the
    /// same numbers the SwiftUI blocks and the native text view draw with,
    /// so the estimate and the layout agree.
    ///
    /// The height ceiling is the GPU's, not a round number: a view taller
    /// than 8,192 px stops rendering below that line, which is the device
    /// report "most notes are getting truncated" / "the bottom half did not
    /// render". 85% of it, before the planner's own safety factor — so a
    /// piece lands well under the limit on a 3× screen, and the round 2,800
    /// is the ceiling on a 2× one.
    private var proseBudget: ProsePlanner.Budget {
        var budget = ProsePlanner.Budget()
        budget.maxPoints = min(budget.maxPoints, 8_192 / max(1, displayScale) * 0.85)
        // Inside the 16pt gutters. Until the probe reports, the planner's
        // own column (an iPhone's) is the estimate — a narrow one, so the
        // first pass can only under-fill a piece, never over-fill it.
        if columnWidth > 0 {
            budget.width = max(200, columnWidth - 32)
        }
        budget.bodyFontSize = bodyFontSize
        budget.lineSpacing = lineSpacing
        budget.blockGap = blockGap
        budget.listRowSpacing = listRowSpacing
        // Both heading tiers, averaged.
        budget.headingTop = (ReaderSpacing.headingTopLevel1 + ReaderSpacing.headingTopLevel3Plus) / 2 * theme.readerBlockSpacing
        budget.headingBottom = headingBottom
        let scale = theme.previewTextScale
        budget.headingFontSizes = [
            UIFont.preferredFont(forTextStyle: .largeTitle).pointSize,
            UIFont.preferredFont(forTextStyle: .title1).pointSize,
            UIFont.preferredFont(forTextStyle: .title2).pointSize,
            UIFont.preferredFont(forTextStyle: .headline).pointSize,
            UIFont.preferredFont(forTextStyle: .subheadline).pointSize,
        ].map { $0 * scale }
        budget.codeFontSize = UIFont.preferredFont(forTextStyle: .footnote).pointSize
        return budget
    }

    /// The prose group, drawn by the native text view — the surface that
    /// carries Copy AND "Read from here" in one menu.
    @ViewBuilder
    private func proseView(_ group: [ProsePlanner.Piece]) -> some View {
        MarkdownProseTextView(
            pieces: group,
            speechText: speechText,
            style: proseStyle,
            accent: UIColor(theme.accentColor),
            onReadFromHere: onReadFromHere,
            onOpenURL: { url in safariURL = url }
        )
    }

    /// The reading-view metrics the prose text view draws with — the same
    /// numbers the SwiftUI blocks use, so the two agree.
    private var proseStyle: MarkdownProseStyle {
        MarkdownProseStyle(
            bodyFontSize: bodyFontSize,
            headingScale: CGFloat(theme.previewTextScale),
            lineSpacing: lineSpacing,
            blockGap: blockGap,
            listRowSpacing: listRowSpacing,
            headingBottom: headingBottom,
            headingTopLevel1: ReaderSpacing.headingTopLevel1 * theme.readerBlockSpacing,
            headingTopLevel3Plus: ReaderSpacing.headingTopLevel3Plus * theme.readerBlockSpacing
        )
    }

    /// A block with its own renderer. `joined` names the edges that
    /// continue into the neighbouring piece — a code block, a quote or a
    /// table cut in two draws without a seam there: no gap, no border, and
    /// the corners that meet are square.
    @ViewBuilder
    private func blockView(_ block: MarkdownText.MarkdownBlock, joined: Set<ProsePlanner.Join> = []) -> some View {
        let openTop = joined.contains(.top)
        let openBottom = joined.contains(.bottom)
        switch block {
        case .heading(let level, _, let spans):
            styledSpans(spans)
                .textSelection(.enabled)
                .font(headingFont(level))
                .padding(.top, openTop ? 0 : (level <= 2 ? ReaderSpacing.headingTopLevel1 * theme.readerBlockSpacing
                                                         : ReaderSpacing.headingTopLevel3Plus * theme.readerBlockSpacing))
                .padding(.bottom, openBottom ? 0 : headingBottom)
        case .paragraph(_, let spans):
            // Runs come from the block's OWN spans. The old path re-parsed
            // the paragraph's plain text, where the image marker is already
            // gone (the alt text took its place) — an inline image rendered
            // only when the paragraph was exactly one image.
            runsView(MarkdownText.runs(from: spans))
                .textSelection(.enabled)
                .lineSpacing(lineSpacing)
                // A paragraph that was cut meets its next piece with a line
                // break's worth of room, not the paragraph gap.
                .padding(.bottom, openBottom ? lineSpacing : blockGap)
        case .bulletList(let items):
            listRows(items, markers: MarkdownText.bulletListMarkers(for: items), openBottom: openBottom)
        case .orderedList(let items, let start):
            // `start` is the number the piece opens on — the source's own,
            // or the continuation when a long list was cut.
            listRows(items, markers: MarkdownText.orderedListMarkers(for: items, start: start), openBottom: openBottom)
        case .quote(_, let spans):
            HStack(alignment: .top, spacing: 10) {
                // E-Ink: the quote rule goes solid ink and square — a crisp
                // printed-style margin note instead of a soft gray pill.
                // A piece that continues the one above drops the rule's
                // clearance, so the two rules meet in a single line.
                Group {
                    if isEInk {
                        Rectangle()
                            .fill(EInk.ink)
                    } else {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.secondary.opacity(0.4))
                    }
                }
                .frame(width: 3)
                .padding(.top, openTop ? 0 : 2)
                styledSpans(spans)
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                    .lineSpacing(quoteLineSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.bottom, openBottom ? 0 : blockGap)
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 4) {
                if let language {
                    Text(language)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(text)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, openTop ? 0 : 10)
            .padding(.bottom, openBottom ? 0 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                codeBlockShape(openTop: openTop, openBottom: openBottom)
                    .fill(Color.secondary.opacity(0.15))
            }
            // E-Ink: square code block with an ink hairline — no soft
            // gray rounding. The hairline stops at an open edge.
            .overlay {
                if isEInk {
                    EdgeStrips(edges: frameEdges(openTop: openTop, openBottom: openBottom),
                               color: EInk.ink, width: EInk.hairline)
                }
            }
            .padding(.bottom, openBottom ? 0 : blockGap)
        case .divider:
            Divider().padding(.vertical, 10)
        case .image(let alt, let url):
            imageView(url: url, alt: alt)
                .padding(.bottom, blockGap)
        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows, openTop: openTop, openBottom: openBottom)
                .padding(.bottom, openBottom ? 0 : blockGap)
        case .math(let display, _):
            // A standalone formula gets its own centred line, set a little
            // larger than the prose around it. Centred is the convention
            // every maths reader uses, and it is what tells the reader
            // "this line is a formula", not a sentence.
            Text(display)
                .font(.system(size: bodyFontSize * 1.15, design: .serif))
                .foregroundStyle(Color.accentColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .padding(.bottom, blockGap)
        }
    }

    /// A block's own box: round corners everywhere, except at an edge that
    /// butts against the neighbouring piece of the same block.
    private func codeBlockShape(openTop: Bool, openBottom: Bool) -> AnyShape {
        if isEInk {
            return AnyShape(Rectangle())
        }
        return AnyShape(UnevenRoundedRectangle(
            topLeadingRadius: openTop ? 0 : 8,
            bottomLeadingRadius: openBottom ? 0 : 8,
            bottomTrailingRadius: openBottom ? 0 : 8,
            topTrailingRadius: openTop ? 0 : 8
        ))
    }

    /// The E-Ink hairline of a cut block: full on the sides, absent on an
    /// open edge — so two pieces of one code block share one outline.
    private func frameEdges(openTop: Bool, openBottom: Bool) -> Edge.Set {
        var edges: Edge.Set = [.leading, .trailing]
        if !openTop { edges.insert(.top) }
        if !openBottom { edges.insert(.bottom) }
        return edges
    }

    /// Lists render with nesting indentation and task checkboxes; completed
    /// tasks read with a strikethrough.
    ///
    /// The markers come from `MarkdownText` — the same strings the native
    /// prose text view uses — so the two renderers cannot disagree about
    /// how a list is numbered (each nesting level counts on its own).
    private func listRows(
        _ items: [MarkdownText.ListItem],
        markers: [String],
        openBottom: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: listRowSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if item.isTask {
                        Image(systemName: item.isDone ? "checkmark.square.fill" : "square")
                            .foregroundStyle(item.isDone ? Color.accentColor : .secondary)
                            .font(.callout)
                    } else {
                        Text(index < markers.count ? markers[index] : "•")
                            .foregroundStyle(.secondary)
                    }
                    listItemBody(item)
                        .textSelection(.enabled)
                        .strikethrough(item.isDone)
                        .foregroundStyle(item.isDone ? .secondary : .primary)
                }
                .padding(.leading, CGFloat(item.level) * 16)
            }
        }
        // A list that was cut meets its next piece with a row's gap, not
        // the block gap.
        .padding(.bottom, openBottom ? listRowSpacing : blockGap)
    }

    /// A list item's content: one composed text — and where the item
    /// carries an inline picture, the picture below it, as a paragraph does.
    @ViewBuilder
    private func listItemBody(_ item: MarkdownText.ListItem) -> some View {
        let spans = item.spans.isEmpty ? [.plain(item.text)] : item.spans
        if spans.contains(where: \.isImage) {
            runsView(MarkdownText.runs(from: spans))
        } else {
            styledSpans(spans)
        }
    }

    /// Tables. The old `Grid` gave every column the width of its WIDEST cell,
    /// so one long sentence stretched the whole table sideways and pushed the
    /// other columns off screen — and because the grid lived in a horizontal
    /// ScrollView the reader had to pan to find them. What a reader expects is
    /// a table that wraps: long cells break across lines, columns share the
    /// width fairly, and the table only scrolls sideways when even a fair
    /// share cannot fit (a genuinely wide table, not a long sentence).
    ///
    /// 2026-10-08 regression fix (device report: content shoved to the left
    /// edge in BOTH orientations after the GFM tables landed): the probe
    /// used to sit at the TOP of the content VStack as a bare `Color.clear`
    /// — but `Color.clear` adopts ANY proposal, including a corrupt one.
    /// When a wide table (or a transient layout hiccup) made the VStack's
    /// proposed width wider than the screen, the probe MEASURED that
    /// overflow and the column math built a table to match it; the wider
    /// table pushed the VStack wider still — a self-consistent feedback
    /// loop that shoved the whole document toward the leading edge and
    /// starved the trailing padding. v1.7.2 never had this because its
    /// probe rode `.background()` of the table's OWN ScrollView: a
    /// background child is laid out at the size of the view it is attached
    /// to and never influences that view's size, so the probe reads the
    /// table's proposed width without feeding the result back into layout.
    /// The probe is back on that topology — per table, background-only —
    /// and the pan ScrollView is UNCONDITIONAL so even a mis-sized table
    /// pans inside its own bounds instead of pushing the document.
    @ViewBuilder
    private func tableView(
        headers: [[MarkdownText.StyledSpan]],
        rows: [[[MarkdownText.StyledSpan]]],
        openTop: Bool,
        openBottom: Bool
    ) -> some View {
        let columnCount = max(headers.count, rows.map(\.count).max() ?? 0)
        grid(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            openTop: openTop,
            openBottom: openBottom
        )
        // Background-only measure of the space the PAN SCROLL VIEW was
        // offered (never of the table's laid-out content — that is the
        // feedback loop). Multiple tables share one measuredWidth; the
        // probe fires per layout pass, so a reflow (rail round trip,
        // rotation) re-measures without waiting for the update cycle.
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { measuredWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { measuredWidth = $0 }
            }
        )
    }

    /// Last container width reported by the tables' measuring reader. Shared
    /// across the note's tables (the column math depends only on width, font
    /// and content — cached per (table, font, width) — so one shared value is
    /// both correct and cheaper than per-table state).
    @State private var measuredWidth: CGFloat = 0

    /// Grid lines and fills. On top of the system background so a table reads the
    /// same in light and dark without a second branch per row — `.secondary`
    /// is semantic, so one value covers both.
    private static var ruleColor: Color { Color.secondary.opacity(0.25) }
    private static var headerFill: Color { Color.secondary.opacity(0.12) }
    private static var stripeFill: Color { Color.secondary.opacity(0.06) }

    @ViewBuilder
    private func grid(
        headers: [[MarkdownText.StyledSpan]],
        rows: [[[MarkdownText.StyledSpan]]],
        columnCount: Int,
        openTop: Bool,
        openBottom: Bool
    ) -> some View {
        // Widths come from the measured container width; fall back to the
        // screen-based estimate for the very first layout pass (measuredWidth
        // is still zero then) so nothing flashes un-sized.
        let layout = cachedLayout(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            availableWidth: measuredWidth > 0 ? measuredWidth : 320
        )
        let content = tableBody(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            widths: layout.widths,
            numeric: layout.numeric,
            // E-Ink: ink rules — a table prints, not glows.
            ruleColor: isEInk ? EInk.ink : Self.ruleColor,
            headerFill: Self.headerFill,
            stripeFill: Self.stripeFill,
            horizontalPadding: layout.horizontalPadding,
            rowSpacing: tableRowSpacing,
            openTop: openTop,
            openBottom: openBottom
        )
        // UNCONDITIONAL pan. The conditional wrapper meant a table whose
        // column math ran against a stale/corrupt width overflowed the
        // document and pushed every following block — the reader's whole
        // content slid toward the leading edge with the trailing padding
        // gone. Inside a ScrollView, overflow pans within the table's own
        // bounds and the document never moves. (v1.7.2 always wrapped its
        // Grid this way and never pushed content.)
        ScrollView(.horizontal, showsIndicators: false) { content }
    }

    /// The grid itself. Split out of `grid` so the scrolling wrapper can be
    /// conditional without duplicating the layout.
    private func tableBody(
        headers: [[MarkdownText.StyledSpan]],
        rows: [[[MarkdownText.StyledSpan]]],
        columnCount: Int,
        widths: [CGFloat],
        numeric: [Bool],
        ruleColor: Color,
        headerFill: Color,
        stripeFill: Color,
        horizontalPadding: CGFloat,
        rowSpacing: CGFloat,
        openTop: Bool,
        openBottom: Bool
    ) -> some View {
        VStack(spacing: 0) {
            // Header. One fill + one rule under it, so the eye reads a
            // header band rather than a bold line of text.
            tableRow(
                cells: headers.padded(to: columnCount, with: []),
                widths: widths,
                numeric: numeric,
                bold: true,
                fill: headerFill,
                ruleColor: ruleColor,
                horizontalPadding: horizontalPadding,
                rowSpacing: rowSpacing
            )
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                tableRow(
                    cells: row.padded(to: columnCount, with: []),
                    widths: widths,
                    numeric: numeric,
                    bold: false,
                    // Zebra on odd rows only — a stripe under the header
                    // would sit next to the header fill and read as one
                    // thick band.
                    fill: index % 2 == 1 ? stripeFill : .clear,
                    ruleColor: ruleColor,
                    horizontalPadding: horizontalPadding,
                    rowSpacing: rowSpacing
                )
            }
        }
        // The frame follows the joins: a table cut between its rows meets
        // its next piece with square corners, so the two read as one table
        // with its header repeated — not as two tables stacked.
        .background {
            if isEInk {
                EdgeStrips(edges: frameEdges(openTop: openTop, openBottom: openBottom), color: EInk.ink, width: EInk.hairline)
            } else {
                UnevenRoundedRectangle(
                    topLeadingRadius: openTop ? 0 : 6,
                    bottomLeadingRadius: openBottom ? 0 : 6,
                    bottomTrailingRadius: openBottom ? 0 : 6,
                    topTrailingRadius: openTop ? 0 : 6
                )
                .strokeBorder(ruleColor, lineWidth: 0.5)
            }
        }
        .clipShape(tableClipShape(openTop: openTop, openBottom: openBottom))
    }

    private func tableClipShape(openTop: Bool, openBottom: Bool) -> AnyShape {
        if isEInk { return AnyShape(Rectangle()) }
        return AnyShape(UnevenRoundedRectangle(
            topLeadingRadius: openTop ? 0 : 6,
            bottomLeadingRadius: openBottom ? 0 : 6,
            bottomTrailingRadius: openBottom ? 0 : 6,
            topTrailingRadius: openTop ? 0 : 6
        ))
    }

    /// One grid row: cells separated by hairline columns. Cells top-align —
    /// a wrapped cell grows downward, never vertically centred against its
    /// neighbours, which is what makes a ragged row look wrong.
    private func tableRow(
        cells: [[MarkdownText.StyledSpan]],
        widths: [CGFloat],
        numeric: [Bool],
        bold: Bool,
        fill: Color,
        ruleColor: Color,
        horizontalPadding: CGFloat,
        rowSpacing: CGFloat
    ) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<widths.count, id: \.self) { index in
                if index > 0 {
                    Rectangle()
                        .fill(ruleColor)
                        // E-Ink: a full-point rule — sub-point dithers.
                        .frame(width: isEInk ? EInk.hairline : 0.5)
                }
                cell(
                    cells[safe: index] ?? [],
                    width: widths[index],
                    numeric: numeric[safe: index] ?? false,
                    bold: bold
                )
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, rowSpacing / 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ruleColor)
                .frame(height: isEInk ? EInk.hairline : 0.5)
        }
    }

    /// One cell. `fixedSize(horizontal:false, vertical:true)` is what makes a
    /// wrapped cell report its FULL height — without it SwiftUI proposes the
    /// ideal (single-line) height and every row comes out one line tall with
    /// the extra text spilling out of the cell.
    @ViewBuilder
    private func cell(_ spans: [MarkdownText.StyledSpan], width: CGFloat, numeric: Bool, bold: Bool) -> some View {
        var content = styledSpans(spans)
        if bold {
            content = content.bold()
        }
        return content
            .monospacedDigit(numeric)
            .multilineTextAlignment(numeric ? .trailing : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: max(1, width), alignment: numeric ? .trailing : .leading)
            // Last in the chain: before this point every call is a Text
            // overload (monospacedDigit(_:) takes an argument on Text, not
            // on the plain View chain).
            .textSelection(.enabled)
    }

    /// The hard ceiling on one column's word floor, and how many words one
    /// column may measure before the floor is considered settled. Both make
    /// the main-thread column math bounded (see `computeLayout`).
    private static let columnWidthCap: CGFloat = 140
    private static let columnWordBudget = 400
    /// Rows sampled per column to decide whether it is a figures column.
    private static let numericRowBudget = 200

    /// Memoized word measurement. Keyed by word + point size; bounded and
    /// cleared wholesale like the layout cache it feeds, because the same
    /// table measures itself again on every width change (every rotation).
    private static var wordWidthCache: [String: CGFloat] = [:]
    private static let wordWidthCacheLimit = 4_000

    private static func wordWidth(_ word: String, at size: CGFloat) -> CGFloat {
        let key = "\(size)|\(word)"
        if let hit = wordWidthCache[key] { return hit }
        let width = word.boundingWidth(at: size)
        if wordWidthCache.count >= wordWidthCacheLimit { wordWidthCache.removeAll() }
        wordWidthCache[key] = width
        return width
    }

    /// A cell's plain text — measurement and numeric-column detection read
    /// strings; the display reads spans.
    private func cellText(_ spans: [MarkdownText.StyledSpan]) -> String {
        spans.map(\.text).joined()
    }

    /// Column math for one table: the widths, which columns are figures,
    /// and whether the floors overflow the container. Nested in the view
    /// (not at file scope) because nothing outside needs it.
    private struct TableLayout {
        var widths: [CGFloat]
        var numeric: [Bool]
        /// The columns cannot fit the container at their word floors.
        var overflows: Bool
        var horizontalPadding: CGFloat
    }

    /// Equal shares over the word floors, with an honest overflow test.
    ///
    /// `minimums[i]` is the longest WORD in column i plus padding: a word is
    /// the only thing that cannot wrap, so it is the only thing that sets a
    /// hard floor. When the floors fit, whatever is left over is split
    /// evenly — that is the notes-app rule, and the reason two ordinary
    /// columns look like two ordinary columns instead of one wide one and
    /// one cramped one. When they do not fit, the table is genuinely wide
    /// and the caller pans it.
    ///
    /// Cached per (content, font, width) like the span cache: measuring a
    /// column means a boundingRect per cell, and a body re-render (theme
    /// tick, playback progress) would otherwise repeat that for every table
    /// on screen. A clear-all on overflow is fine — this is a handful of
    /// measurements, not a parse.
    private static var tableLayoutCache: [String: TableLayout] = [:]
    private static let tableLayoutCacheLimit = 64

    private func cachedLayout(
        headers: [[MarkdownText.StyledSpan]],
        rows: [[[MarkdownText.StyledSpan]]],
        columnCount: Int,
        availableWidth: CGFloat
    ) -> TableLayout {
        let key = "\(headers.map(cellText).joined(separator: "\u{1}"))\u{2}\(rows.map { $0.map(cellText).joined(separator: "\u{1}") }.joined(separator: "\u{2}"))\u{3}\(bodyFontSize)\u{4}\(availableWidth)"
        if let hit = Self.tableLayoutCache[key] { return hit }
        let layout = computeLayout(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            availableWidth: availableWidth
        )
        if Self.tableLayoutCache.count >= Self.tableLayoutCacheLimit {
            Self.tableLayoutCache.removeAll()
        }
        Self.tableLayoutCache[key] = layout
        return layout
    }

    private func computeLayout(
        headers: [[MarkdownText.StyledSpan]],
        rows: [[[MarkdownText.StyledSpan]]],
        columnCount: Int,
        availableWidth: CGFloat
    ) -> TableLayout {
        let headerTexts = headers.map(cellText)
        let rowTexts = rows.map { $0.map(cellText) }
        guard columnCount > 0 else {
            return TableLayout(widths: [], numeric: [], overflows: false, horizontalPadding: tableCellPadding)
        }
        // Rules are hairline but they take layout width, so the border and
        // the separators are part of "chrome" here — omitting them hands out
        // ~1pt more than fits and the last column clips.
        let horizontalPadding = min(tableCellPadding, 12)
        let chrome = horizontalPadding * 2 * CGFloat(columnCount) + CGFloat(columnCount - 1) * 0.5
        let usable = max(1, availableWidth - chrome)

        let columns: [[String]] = (0..<columnCount).map { index in
            [headerTexts[safe: index] ?? ""] + rowTexts.compactMap { $0[safe: index] ?? "" }
        }
        // Word-floor measurement, BOUNDED. This runs on the main thread
        // inside the view body, and it used to measure every word of every
        // cell of every table — thousands of `NSString.size(withAttributes:)`
        // calls. A note with several long tables blocked the main thread for
        // 20-30 s on rotation (the HangWatchdog "shelf backfill cancelled"
        // / frozen-ui report), and rotation makes it worse every time: the
        // layout cache is keyed by width, so every rotation misses it.
        //
        // Three bounds, none of which can change the result:
        //   * measurements are memoized by (word, size) — a header word
        //     repeated down a column costs one measurement, not forty;
        //   * a column stops at the 140pt cap, which is where the floor is
        //     clamped anyway, so measuring further is pure waste;
        //   * a column stops after `wordBudget` distinct words — beyond that
        //     the longest-word floor is already pinned by long content, and
        //     the cap is what the layout uses.
        let floors: [CGFloat] = columns.map { cells in
            var longestWord: CGFloat = 0
            var measured = 0
            outer: for cell in cells {
                for word in cell.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                    let width = Self.wordWidth(String(word), at: bodyFontSize)
                    if width > longestWord { longestWord = width }
                    measured += 1
                    if longestWord >= Self.columnWidthCap || measured >= Self.columnWordBudget { break outer }
                }
            }
            // A cap keeps one absurd token (a base64 blob, a long URL) from
            // claiming a whole screen; the text wraps or truncates instead.
            return max(24, min(longestWord, Self.columnWidthCap))
        }
        // Same bound as the word floors: numeric detection reads strings
        // only (no layout cost), but a 4000-row table's column should not
        // scan all of them to decide alignment. The first rows decide; a
        // figure column is figures in its first rows.
        let numeric: [Bool] = columns.map { cells in
            let values = cells
                .prefix(Self.numericRowBudget)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !values.isEmpty else { return false }
            // Thousands separators, a leading sign and a trailing unit are
            // all figures for a reader's purposes.
            return values.allSatisfy { value in
                var stripped = value.replacingOccurrences(of: ",", with: "")
                stripped = stripped.replacingOccurrences(of: " ", with: "")
                if stripped.hasPrefix("-") || stripped.hasPrefix("+") {
                    stripped = String(stripped.dropFirst())
                }
                // Keep a decimal tail: "3.5" is numeric, "3.5 kg" is not
                // (that column is prose that happens to start with a number).
                if let dot = stripped.lastIndex(of: ".") {
                    stripped = String(stripped[stripped.index(after: dot)...])
                }
                return !stripped.isEmpty && stripped.allSatisfy(\.isNumber)
            }
        }

        let floorsTotal = floors.reduce(0, +)
        let overflows = floorsTotal > usable
        var widths: [CGFloat]
        if overflows {
            // Genuinely wide: every column gets its floor and the table pans.
            widths = floors
        } else {
            let leftover = (usable - floorsTotal) / CGFloat(columnCount)
            widths = floors.map { $0 + leftover }
        }
        return TableLayout(
            widths: widths,
            numeric: numeric,
            overflows: overflows,
            horizontalPadding: horizontalPadding
        )
    }

    // MARK: - Inline runs

    /// Paragraphs render as ONE composed Text so words wrap naturally across
    /// runs (the old FlowLayout forced run-level wrapping, overflowing to the
    /// edge). Links become real AttributedString links opened via the
    /// environment's openURL; inline images stand alone below the paragraph.
    @ViewBuilder
    private func runsView(_ runs: [MarkdownText.InlineRun]) -> some View {
        if let composed = composedText(runs) {
            composed
        }
        ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
            if case .image(let alt, let url) = run {
                imageView(url: url, alt: alt)
            }
        }
    }

    private func composedText(_ runs: [MarkdownText.InlineRun]) -> Text? {
        var composed: Text?
        for run in runs {
            let piece: Text
            switch run {
            case .text(let s, let bold, let italic, let code, let strike):
                // The flags come from the AST — cmark strips the `**`/`*`
                // markers and sets them on the span, so the styling is
                // applied here rather than re-found by a regex.
                var text = Text(s)
                if bold { text = text.bold() }
                if italic { text = text.italic() }
                if strike { text = text.strikethrough() }
                if code { text = text.font(.system(.callout, design: .monospaced)) }
                piece = text
            case .link(let label, let urlString):
                var attrs = AttributedString(label)
                attrs.foregroundColor = .accentColor
                attrs.underlineStyle = .single
                if let url = URL(string: urlString) { attrs.link = url }
                piece = Text(attrs)
            case .math(let display, _):
                // A formula rides INSIDE the paragraph's Text, so the words
                // around it still wrap naturally. It is set in the maths
                // face and tinted, which is what tells the reader "this is
                // a formula", not a stray Greek letter.
                piece = mathText(display)
            case .image:
                continue
            }
            composed = composed.map { $0 + piece } ?? piece
        }
        return composed
    }

    // MARK: - Emphasis styling

    /// Text built from the block's own AST spans.
    ///
    /// The AST has ALREADY resolved emphasis — cmark strips the `**` and
    /// `*` markers and sets the span's flags instead. So the styling comes
    /// from those flags, not from a second regex pass over the text (the
    /// old `styledText` path, which could only ever find markers that the
    /// AST had already removed).
    ///
    /// Applying the FLAGS is also what lets a maths span keep its own
    /// appearance: the formula is typeset in the maths face and tinted,
    /// which tells the reader "this is a formula", not a stray Greek
    /// letter in the prose.
    ///
    /// The blocks that render through this path (headings, quotes, list
    /// items, table cells) previously joined their spans into one string,
    /// which dropped BOTH the emphasis flags and the maths distinction.
    private func styledSpans(_ spans: [MarkdownText.StyledSpan]) -> Text {
        var composed = Text("")
        for span in spans {
            if let formula = span.math {
                composed = composed + mathText(formula.display)
                continue
            }
            var piece = Text(span.text)
            if span.bold { piece = piece.bold() }
            if span.italic { piece = piece.italic() }
            if span.strike { piece = piece.strikethrough() }
            if span.code {
                piece = piece.font(.system(.callout, design: .monospaced))
            }
            composed = composed + piece
        }
        return composed
    }

    /// A formula in the preview's maths face.
    private func mathText(_ display: String) -> Text {
        Text(display)
            .font(.system(size: bodyFontSize * 1.02, design: .serif))
            .foregroundStyle(Color.accentColor)
    }

    // MARK: - Images

    /// Image renderer: thumbnail-first resolution (never re-downloads a
    /// cached `speechnotes://` image), remote fallback, tap to zoom.
    /// We resolve the URL *before* creating the image view so the zoom
    /// sheet doesn't need to re-derive it from the alt text.
    /// Images render at full available width (Joplin parity): the thumbnail
    /// is generated at 1200px long edge, and we use `.aspectRatioFit` +
    /// explicit maxWidth so the image fills the screen horizontally.
    @ViewBuilder
    private func imageView(url: String, alt: String) -> some View {
        if let local = localImageURL(url) {
            CachedImage(url: local, alt: alt, zoomable: true) {
                zoomedImage = (url: local, alt: alt)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 14)
        } else if let remote = RemoteImageStore.flexibleURL(url) {
            CachedImage(url: remote, alt: alt, zoomable: true) {
                zoomedImage = (url: remote, alt: alt)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 14)
        } else {
            Image(systemName: "photo")
                .foregroundStyle(.secondary)
        }
    }

    /// Local target → pre-resolved on-disk URL (populated off-main by
    /// refreshCaches); nil for remote/unknown targets.
    private func localImageURL(_ target: String) -> URL? {
        guard NoteImageStore.parseLocalTarget(target) != nil else { return nil }
        return resolvedImages[target]
    }

    /// Headings follow the reader's text-size multiplier like body text
    /// does. `.title`/`.title2`/... are fixed Dynamic Type steps, so the
    /// Appearance slider used to move the paragraphs and leave the
    /// headings exactly where they were — "the resizer does nothing for
    /// headers" (device report). Each step is now the Dynamic Type size ×
    /// the user's multiplier, computed once per body evaluation.
    private func headingFont(_ level: Int) -> Font {
        let scale = theme.previewTextScale
        switch level {
        case 1: return .system(size: UIFont.preferredFont(forTextStyle: .largeTitle).pointSize * scale, weight: .bold)
        case 2: return .system(size: UIFont.preferredFont(forTextStyle: .title1).pointSize * scale, weight: .semibold)
        case 3: return .system(size: UIFont.preferredFont(forTextStyle: .title2).pointSize * scale, weight: .semibold)
        case 4: return .system(size: UIFont.preferredFont(forTextStyle: .headline).pointSize * scale, weight: .semibold)
        default: return .system(size: UIFont.preferredFont(forTextStyle: .subheadline).pointSize * scale, weight: .semibold)
        }
    }
}

/// Thin wrapper around SFSafariViewController so SwiftUI can show it via
/// `.sheet(item:)`. No toolbar chrome — we want a minimal in-app browser.
/// (`URL: Identifiable` lives in StorageSettingsView.swift — one conformance only.)
struct SafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

/// Environment key so the preview can resolve note-scoped image caches.
/// Set by NoteEditorView via `.environment(\.noteId, noteId)`.
struct NoteIdKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var noteId: UUID? {
        get { self[NoteIdKey.self] }
        set { self[NoteIdKey.self] = newValue }
    }
}

private extension Array {
    /// Element at `index`, or nil — used for ragged table rows, where a row
    /// may legitimately have fewer cells than the header.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private extension String {
    /// Rendered width of the string at a font size. Used by the table layout
    /// to find the narrowest width a column can take without clipping a word.
    func boundingWidth(at fontSize: CGFloat) -> CGFloat {
        (self as NSString).boundingRect(
            with: CGSize(width: .greatestFiniteMagnitude, height: fontSize * 2),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: UIFont.systemFont(ofSize: fontSize)],
            context: nil
        ).width
    }
}

extension Array {
    /// `count` cells, padded with `filler` — a ragged table row's missing
    /// cells (every column read has to tolerate a short row either way).
    func padded(to count: Int, with filler: @autoclosure () -> Element) -> [Element] {
        guard self.count < count else { return self }
        return self + Array(repeating: filler(), count: count - self.count)
    }
}

extension Text {
    /// Monospaced digits for a column of figures, so 1,000 and 8 line up on
    /// the same digit cell instead of jittering. A no-op for prose.
    func monospacedDigit(_ enabled: Bool) -> Text {
        enabled ? monospacedDigit() : self
    }
}

/// Straight hairlines along the given edges of a block — the frame of a
/// block that was cut, where the edge shared with the neighbouring piece
/// must stay open.
private struct EdgeStrips: View {
    let edges: Edge.Set
    let color: Color
    let width: CGFloat

    var body: some View {
        ZStack {
            if edges.contains(.top) {
                VStack(spacing: 0) { color.frame(height: width); Spacer() }
            }
            if edges.contains(.bottom) {
                VStack(spacing: 0) { Spacer(); color.frame(height: width) }
            }
            if edges.contains(.leading) {
                HStack(spacing: 0) { color.frame(width: width); Spacer() }
            }
            if edges.contains(.trailing) {
                HStack(spacing: 0) { Spacer(); color.frame(width: width) }
            }
        }
    }
}
