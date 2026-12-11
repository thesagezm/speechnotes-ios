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

    /// The parsed note and its RENDER PLAN, built OFF the main thread.
    ///
    /// The old code parsed the markdown on the main thread — TWICE: once
    /// in `refreshCaches` and once more in the `blocks` getter, which ran
    /// on EVERY body evaluation (a theme tick, an image load, a scroll
    /// state change…). A large note therefore re-parsed itself
    /// continuously, which is what made big notes slow to scroll, and
    /// what took the app down in LiveContainer. The parse now happens
    /// once, off the main thread, and the body only reads the plan.
    @State private var parsed: ParsedNote?
    /// Guards against a stale parse landing after a newer one: every
    /// refresh takes a number, and only the newest may write the state.
    @State private var parseGeneration: Int = 0
    /// Local image target → pre-resolved on-disk URL, built off-main so the
    /// first render never does thumbnail I/O inside the view body.
    @State private var resolvedImages: [String: URL] = [:]

    /// The note as the body draws it: the blocks, and the items (prose
    /// groups and single blocks) they were grouped into.
    struct ParsedNote {
        let source: String
        let items: [RenderedItem]
    }

    /// What the preview renders, in reading order: a GROUP of prose blocks
    /// (one native text view) or a single block that keeps its own
    /// renderer.
    enum RenderedItem {
        case prose([MarkdownText.MarkdownBlock])
        case block(MarkdownText.MarkdownBlock)
    }

    /// How many characters of prose go into ONE native text view.
    ///
    /// A text view lays out its WHOLE content as soon as it is on
    /// screen — a 200 000-character note in a single view is one TextKit
    /// layout of tens of thousands of lines, and the memory that goes
    /// with it is what crashed the app under LiveContainer. Chunks keep
    /// every layout small, and the lazy stack then only materialises the
    /// chunks near the screen. The chunk boundary falls on a block
    /// boundary, so no paragraph is split in half.
    static let maxProseChunkChars = 4_000

    /// The items the body draws — the cached plan, never a re-grouping
    /// of the blocks on every evaluation.
    private var items: [RenderedItem] {
        guard let parsed, parsed.source == markdown else { return [] }
        return parsed.items
    }

    private var parsedNoteId: UUID { envNoteId ?? UUID() }

    /// Body font follows Dynamic Type (pre-bisect behavior) scaled by the
    /// user's reading-size setting — not a hard-coded 17pt.
    private var bodyFontSize: CGFloat {
        UIFont.preferredFont(forTextStyle: .body).pointSize * theme.previewTextScale
    }

    var body: some View {
        ScrollView {
            // LAZY: only the items near the screen are built. With one
            // item per block the whole note used to be materialised at
            // once — for a large note that is the whole note's view tree
            // AND its whole text laid out, which is what made scrolling
            // stutter and, in LiveContainer, crash the app.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .prose(let group):
                        proseView(group)
                    case .block(let block):
                        blockView(block)
                    }
                }
                // The parse is off the main thread, so for a moment there
                // is nothing to draw. Say so instead of showing an empty
                // page. (An EMPTY note is not "preparing" — it has
                // nothing to show and says so below.)
                if parsed?.source != markdown {
                    parsingPlaceholder
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Reading text scale (user-controlled in Appearance settings).
            // Multiply only Text-bearing content — code is monospaced already.
            .font(.system(size: bodyFontSize))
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

    /// Shown while the note is being parsed off the main thread.
    private var parsingPlaceholder: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("Preparing…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 24)
    }

    /// Parse the note OFF the main thread and resolve its images.
    ///
    /// The parse is the expensive part of opening a large note (cmark over
    /// the whole document), so it never runs on the main thread any more.
    /// The plan it produces — the blocks, grouped into bounded prose
    /// chunks — is what the body draws.
    private func refreshCaches() {
        let source = markdown
        parseGeneration &+= 1
        let generation = parseGeneration
        let noteId = parsedNoteId
        let realNoteId = envNoteId
        Task.detached(priority: .userInitiated) {
            let blocks = MarkdownText.blocks(source)
            let items = Self.makeRenderPlan(blocks)
            let targets = Self.collectImageTargets(from: blocks)
            await MainActor.run {
                // A newer parse has already landed: this one is stale.
                guard generation == parseGeneration else { return }
                parsed = ParsedNote(source: source, items: items)
                resolveImages(targets, noteId: noteId, realNoteId: realNoteId)
            }
        }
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
            default: break
            }
        }
        return out
    }

    // MARK: - Blocks

    /// The render plan: the blocks grouped into what the body draws.
    ///
    /// The grouping is what keeps the view count BOUNDED: a note with two
    /// hundred paragraphs is two hundred paragraphs in ONE text view, not
    /// two hundred views. The chunking is what keeps the text view's
    /// CONTENT bounded: a prose group never grows past
    /// `maxProseChunkChars`, so no text view ever holds a whole huge
    /// note (see the constant for why that matters).
    static func makeRenderPlan(_ blocks: [MarkdownText.MarkdownBlock]) -> [RenderedItem] {
        var items: [RenderedItem] = []
        var group: [MarkdownText.MarkdownBlock] = []
        var groupChars = 0
        func flush() {
            if !group.isEmpty {
                items.append(.prose(group))
                group = []
                groupChars = 0
            }
        }
        for block in blocks {
            if isProse(block) {
                let length = estimatedLength(of: block)
                // The chunk closes BEFORE the block that would overflow it,
                // so a chunk never holds more than the cap (a single
                // oversized paragraph is its own chunk — it cannot be
                // split without cutting a sentence in half).
                if groupChars > 0, groupChars + length > maxProseChunkChars {
                    flush()
                }
                group.append(block)
                groupChars += length
            } else {
                flush()
                items.append(.block(block))
            }
        }
        flush()
        return items
    }

    /// How many characters a block contributes — the measure the chunking
    /// uses. It counts the SPANS (the text the reader sees), not the
    /// markdown source.
    static func estimatedLength(of block: MarkdownText.MarkdownBlock) -> Int {
        switch block {
        case .heading(_, _, let spans), .paragraph(_, let spans), .quote(_, let spans):
            return spans.reduce(0) { $0 + $1.text.count }
        case .bulletList(let items), .orderedList(let items):
            return items.reduce(0) { $0 + $1.text.count }
        case .code(_, let text):
            return text.count
        case .image(_, let url):
            return url.count
        case .table(let headers, let rows):
            let headerChars = headers.reduce(0) { $0 + $1.reduce(0) { $0 + $1.text.count } }
            let rowChars = rows.reduce(0) { $0 + $1.reduce(0) { $0 + $1.reduce(0) { $0 + $1.text.count } } }
            return headerChars + rowChars
        case .math(let display, _):
            return display.count
        case .divider:
            return 0
        }
    }

    /// Whether a block belongs in the native prose text view.
    ///
    /// The quote keeps its SwiftUI renderer — its vertical rule is drawn
    /// there, and a text view has no paragraph border. A block carrying an
    /// INLINE IMAGE does too: the picture is a SwiftUI view, so the whole
    /// block stays on the SwiftUI path (the prose text view cannot draw a
    /// picture inline).
    static func isProse(_ block: MarkdownText.MarkdownBlock) -> Bool {
        switch block {
        case .heading(_, _, let spans):
            return !spans.contains(where: \.isImage)
        case .paragraph(_, let spans):
            return !spans.contains(where: \.isImage)
        case .bulletList(let items), .orderedList(let items):
            return !items.contains { item in
                item.spans.contains(where: \.isImage)
            }
        default:
            return false
        }
    }

    /// The prose group, drawn by the native text view — the surface that
    /// carries Copy AND "Read from here" in one menu.
    @ViewBuilder
    private func proseView(_ group: [MarkdownText.MarkdownBlock]) -> some View {
        MarkdownProseTextView(
            blocks: group,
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

    @ViewBuilder
    private func blockView(_ block: MarkdownText.MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, _, let spans):
            styledSpans(spans)
                .textSelection(.enabled)
                .font(headingFont(level))
                .padding(.top, level <= 2 ? ReaderSpacing.headingTopLevel1 * theme.readerBlockSpacing
                                         : ReaderSpacing.headingTopLevel3Plus * theme.readerBlockSpacing)
                .padding(.bottom, headingBottom)
        case .paragraph(_, let spans):
            // Runs come from the block's OWN spans. The old path re-parsed
            // the paragraph's plain text, where the image marker is already
            // gone (the alt text took its place) — an inline image rendered
            // only when the paragraph was exactly one image.
            runsView(MarkdownText.runs(from: spans))
                .textSelection(.enabled)
                .lineSpacing(lineSpacing)
                .padding(.bottom, blockGap)
        case .bulletList(let items):
            listRows(items, markers: MarkdownText.bulletListMarkers(for: items))
        case .orderedList(let items):
            listRows(items, markers: MarkdownText.orderedListMarkers(for: items))
        case .quote(_, let spans):
            HStack(alignment: .top, spacing: 10) {
                // E-Ink: the quote rule goes solid ink and square — a crisp
                // printed-style margin note instead of a soft gray pill.
                if isEInk {
                    Rectangle()
                        .fill(EInk.ink)
                        .frame(width: 3)
                        .padding(.top, 2)
                } else {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.secondary.opacity(0.4))
                        .frame(width: 3)
                        .padding(.top, 2)
                }
                styledSpans(spans)
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                    .lineSpacing(quoteLineSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.bottom, blockGap)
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
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // E-Ink: square code block with an ink hairline — no soft
                // gray rounding.
                if isEInk {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.15))
                        .overlay(Rectangle().strokeBorder(EInk.ink, lineWidth: EInk.hairline))
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.15))
                }
            }
            .padding(.bottom, blockGap)
        case .divider:
            Divider().padding(.vertical, 10)
        case .image(let alt, let url):
            imageView(url: url, alt: alt)
                .padding(.bottom, blockGap)
        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)
                .padding(.bottom, blockGap)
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

    /// Lists render with nesting indentation and task checkboxes; completed
    /// tasks read with a strikethrough.
    ///
    /// The markers come from `MarkdownText` — the same strings the native
    /// prose text view uses — so the two renderers cannot disagree about
    /// how a list is numbered (each nesting level counts on its own).
    private func listRows(
        _ items: [MarkdownText.ListItem],
        markers: [String]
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
                    styledSpans(item.spans.isEmpty ? [.plain(item.text)] : item.spans)
                        .textSelection(.enabled)
                        .strikethrough(item.isDone)
                        .foregroundStyle(item.isDone ? .secondary : .primary)
                }
                .padding(.leading, CGFloat(item.level) * 16)
            }
        }
        .padding(.bottom, blockGap)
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
    private func tableView(headers: [[MarkdownText.StyledSpan]], rows: [[[MarkdownText.StyledSpan]]]) -> some View {
        let columnCount = max(headers.count, rows.map(\.count).max() ?? 0)
        grid(
            headers: headers,
            rows: rows,
            columnCount: columnCount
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
        columnCount: Int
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
            rowSpacing: tableRowSpacing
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
        rowSpacing: CGFloat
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
        .background {
            if isEInk {
                Rectangle().strokeBorder(EInk.ink, lineWidth: EInk.hairline)
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(ruleColor, lineWidth: 0.5)
            }
        }
        .clipShape(isEInk ? AnyShape(Rectangle()) : AnyShape(RoundedRectangle(cornerRadius: 6)))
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
