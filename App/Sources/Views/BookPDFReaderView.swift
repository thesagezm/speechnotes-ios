import SwiftUI
import PDFKit
import SpeechLogic

/// The PDF reader: PDFKit's own lazy engine at full fidelity (original
/// layout, images, fonts, zoom — the reason PDF gets a native viewer instead
/// of a text conversion). Outline sidebar comes from the PDF's outline tree;
/// position (page index + fraction) persists to the book manifest.
///
/// v1.5: TTS rides on the same machinery as the epub reader — chapters come
/// from the book's manifest (outline / heading / page-range resolved), play
/// starts at the chapter containing the current page, and while the book
/// speaks with read-along on, the PDF surface swaps to the native
/// ReadAlongView. PDFKit cannot highlight mid-page anyway, so read-along
/// tracks by PAGE: on return from read-along the reader jumps to the page
/// that was sounding (via the per-page offsets sidecar the extraction writes).
struct BookPDFReaderView: View {
    let book: Book
    let store: BooksStore
    @EnvironmentObject private var player: SpeechPlayer
    @EnvironmentObject private var appTheme: AppTheme
    @Environment(\.scenePhase) private var scenePhase
    /// Visual reading time — same fold pattern as the epub reader.
    @State private var readingRecorder = StatsRecorder(kind: .reading)

    @State private var currentPage: Int
    @State private var pageCount: Int
    @State private var pdfView: PDFView?
    @State private var outlineRows: [OutlineRow] = []
    @State private var showingOutline = false
    /// The book's persisted force-OCR flag (scanner watermark the automatic
    /// detector cannot recognize, or a mixed document the user wants fully
    /// OCR'd). Local state mirrors the manifest so the button toggles
    /// immediately; the write-back goes through the store.
    @State private var forceOCROn: Bool
    /// True until the reader's document lands — the open itself is the
    /// expensive part and runs off main (see BookPDFView), so the surface
    /// says so instead of sitting blank.
    @State private var pdfLoading = true
    /// Collapsed outline row ids (round 6: the TOC is a drop-down tree —
    /// entries with children get a chevron and fold their subtree).
    @State private var collapsedOutlineRows: Set<Int> = []
    /// Page whose text was last sounding during read-along — applied to the
    /// PDFView when read-along ends (the surface is swapped out while active,
    /// so there is nothing to scroll under the text).
    @State private var soundingPage: Int?
    /// Per-page UTF-16 offsets of the PLAYING chapter's speech text, loaded
    /// from the sidecar written at extraction time.
    @State private var playingPageOffsets: [PdfPageOffset] = []
    /// A page jump requested before the document had finished opening. The
    /// open runs off main and on a big scanned PDF it takes seconds — a
    /// Contents tap in that window used to be dropped silently. Held here
    /// and applied when the document lands.
    @State private var pendingPage: Int?
    @AppStorage("readAlongEnabled") private var readAlongEnabled = true

    init(book: Book, store: BooksStore) {
        self.book = book
        self.store = store
        let saved = book.position
        _currentPage = State(initialValue: saved?.chapterIndex ?? 0)
        _pageCount = State(initialValue: book.pageCount ?? 0)
        _forceOCROn = State(initialValue: book.forceOCR)
    }

    private var showsReadAlong: Bool {
        readAlongEnabled
            && player.readAlongActive
            && player.nowPlayingBookId == book.id.uuidString
    }

    /// The book's CURRENT manifest entry.
    ///
    /// The reader is handed a `Book` snapshot at navigation time, and that
    /// snapshot goes stale: the shelf backfill resolves the chapter list
    /// (`pdfChapters`) and the scan flag AFTER the book is opened, and the
    /// reader never sees them. A PDF whose chapters were resolved late
    /// therefore had NO chapter list in the reader — the steppers had
    /// nothing to walk, and the page bar showed a bare page count while
    /// the Contents sheet showed a full outline. Reading the live entry
    /// closes that gap.
    private var liveBook: Book {
        store.books.first(where: { $0.id == book.id })
            ?? store.deletedBooks.first(where: { $0.id == book.id })
            ?? book
    }

    /// The chapter list the reader navigates — the LIVE one, so a chapter
    /// list resolved after the reader opened still applies.
    private var chapters: [PdfChapter] {
        liveBook.pdfChapters ?? book.pdfChapters ?? []
    }

    private var hasChapters: Bool {
        !chapters.isEmpty
    }

    /// The manifest chapter containing the page on screen — where Listen
    /// starts (and what the player bar's controls act on).
    private var chapterForCurrentPage: Int? {
        chapters.firstIndex { currentPage >= $0.startPage && currentPage <= $0.endPage }
    }

    /// Tap-to-hide chrome — PER-SURFACE storage (round 5): each reader hides
    /// and shows its own title bar; the old app-wide key stranded hidden
    /// bars across surfaces.
    @AppStorage("immersiveBars.pdf") private var immersiveBarsHidden = false
    /// Portrait bottom controls collapsed to the Notes-style pill (shared
    /// with the EPUB + audiobook readers).
    @AppStorage("bookBarMinimized") private var bookBarMinimized = false

    /// Reader + playback, arranged per orientation — same guided-rotation
    /// shape as the EPUB reader: one GeometryReader, one content identity, an
    /// explicit transition between the two arrangements.
    @ViewBuilder
    private var readerLayout: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            ZStack(alignment: .bottom) {
                if landscape, hasChapters {
                    // Round 6: the bottom page-number band is GONE in
                    // landscape — it covered the page it named (user
                    // request). The toolbar and the TOC carry navigation;
                    // the rail carries playback.
                    HStack(spacing: 0) {
                        readerSurface
                            // Leading column is the flexible one (see
                            // PlaybackRail.body for why the rail's width can
                            // never be left to the host HStack).
                            .layoutPriority(-1)
                        railPlayerBar
                            .layoutPriority(1)
                    }
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    VStack(spacing: 0) {
                        readerSurface
                        // 2026-10-25 device feedback: the page/chapter bar
                        // used to survive the minimise, leaving the
                        // next/previous controls and the chapter number
                        // stacked above the collapsed pill. While minimised
                        // it is GONE (the steppers ride the pill) and the
                        // page takes the space back.
                        //
                        // A PDF with NO chapters has no playback bar — and
                        // therefore no minimise button of its own — so its
                        // page bar must stay: the shared preference could
                        // otherwise leave such a PDF with no navigation at
                        // all.
                        if !bookBarMinimized || !hasChapters {
                            pageBar
                        }
                        if hasChapters {
                            playerBar
                        }
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: landscape)
            // Books-UI round (2026-10-26): the fill behind the tab bar (and
            // behind the status bar while the chrome is hidden) is the PDF
            // canvas colour, not a system slab — the user's "the fill behind
            // the tab bar should show the book up to the very bottom". Only
            // the COLOUR bleeds: PDF pages are fixed geometry, so the chrome
            // keeps reserving its window and the page's bottom edge stays
            // readable — the margin the user asked for at the end of a page.
            // The landscape rail column and its visuals are untouched.
            .background(
                pdfCanvasColor.ignoresSafeArea(edges: immersiveBarsHidden ? .all : .bottom)
            )
        }
    }

    /// The PDF canvas colour — pinned to `.systemBackground` on the PDFView
    /// itself (BookPDFView.makeUIView) so pages float on one deterministic
    /// tone; the bleed behind the tab bar / status bar uses the same value.
    private var pdfCanvasColor: Color { Color(.systemBackground) }

    /// Trailing rail for landscape — PDF twin of the editor's rail, plus the
    /// per-chapter export button the portrait bar carries. The stepper rides
    /// the rail and steps CHAPTERS (the EPUB reader's semantics, user
    /// request): the chapter is the unit the player speaks, and portrait
    /// carries the same chevrons in its chapter bar. Page stepping stays in
    /// PDFKit's own scroll/swipe and the Contents sheet.
    private var railPlayerBar: some View {
        PlaybackRail(
            action: PlaybackRail.Action(
                onChangeVoice: nil,
                onTogglePlay: {
                    Task {
                        await BookPlaybackController.shared.togglePlay(
                            book: book,
                            chapterIndex: chapterForCurrentPage ?? 0,
                            // THE fix for "play starts at page 1": a fresh
                            // play begins at the page on screen (mapped
                            // through the chapter's page-offset sidecar);
                            // a meaningful stored bookmark still wins —
                            // the player decides between the two.
                            from: .page(currentPage)
                        )
                    }
                },
                onStop: { player.stop() },
                onToggleReadAlong: { readAlongEnabled.toggle() },
                readAlongOn: readAlongEnabled,
                rate: player.rateMultiplier,
                onRateChange: { player.rateMultiplier = $0 },
                onStepBack: { goChapter(currentChapterIndex - 1) },
                onStepForward: { goChapter(currentChapterIndex + 1) },
                stepLabel: railStepLabel,
                stepBackEnabled: currentChapterIndex > 0,
                stepForwardEnabled: totalChapters == 0
                    || currentChapterIndex < totalChapters - 1
            ),
            voiceLabel: player.currentVoiceDescription,
            progress: player.progress,
            isGenerating: chapterIsActive && player.state == .generating,
            isPlayEnabled: true,
            sessionActive: chapterIsActive
                && (player.state == .speaking || player.state == .paused || player.state == .generating),
            // The glyph follows the PLAYER's speaking state, not the book's
            // narrowed session: the rail used to need a non-nil progress as
            // well, and progress is nil until the engine's first chunk
            // reports in — so the button stayed "play" while the audio was
            // already running (the landscape play/pause bug).
            isSpeaking: chapterIsActive && player.state == .speaking,
            extraTrailing: AnyView(
                Button {
                    Haptics.tap()
                    Task {
                        await BookPlaybackController.shared.exportChapter(
                            book: book,
                            chapterIndex: chapterForCurrentPage ?? 0
                        )
                    }
                } label: {
                    if player.isExporting {
                        ProgressView()
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.footnote)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 30, height: 30)
                            .einkPaper { Circle().fill(Color.secondary.opacity(0.12)) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(player.isExporting)
                .accessibilityLabel("Export chapter audio")
            )
        )
    }

    private var chapterIsActive: Bool {
        player.nowPlayingBookId == book.id.uuidString
    }

    /// The manifest chapter the visible page sits in.
    ///
    /// The page normally falls inside one chapter's range. When it does
    /// NOT — a page the chapter resolver skipped, a list that is out of
    /// date with the document, a page in a gap — the old answer was
    /// `chapters.count - 1`: THE LAST CHAPTER. That is the whole
    /// "next chapter only jumps to the last chapter" report: the fallback
    /// put the reader on the last chapter, and `goChapter`'s clamp
    /// (`min(chapters.count - 1, index)`) folded the next press straight
    /// back onto the same last chapter, so the chevrons never moved.
    ///
    /// The honest answer for a page outside every range is the chapter it
    /// belongs to: the one that STARTS at-or-before it. Only a page
    /// before the very first chapter belongs to chapter 0.
    private var currentChapterIndex: Int {
        let chapters = self.chapters
        guard !chapters.isEmpty else { return 0 }
        if let index = chapters.firstIndex(where: { currentPage >= $0.startPage && currentPage <= $0.endPage }) {
            return index
        }
        // Outside every range: the chapter that starts at-or-before the
        // page (the page is inside that chapter's territory).
        if let index = chapters.lastIndex(where: { $0.startPage <= currentPage }) {
            return index
        }
        // Before the first chapter (cover/colophon): step from its start.
        return 0
    }

    private var totalChapters: Int { chapters.count }

    /// "Ch 3/9 · p 42" — the landscape rail's position readout.
    private var railStepLabel: String? {
        guard totalChapters > 0 else {
            return pageCount > 0 ? "p \(currentPage + 1)/\(pageCount)" : nil
        }
        var label = "Ch \(currentChapterIndex + 1)/\(totalChapters)"
        if pageCount > 0 { label += " · p \(currentPage + 1)" }
        return label
    }

    /// "Chapter 3 of 9 — The Reunion" (portrait chapter bar), or the page
    /// count alone when the PDF resolved no chapters.
    private var chapterBarLabel: String {
        let chapters = self.chapters
        guard !chapters.isEmpty else {
            return pageCount > 0 ? "Page \(currentPage + 1) of \(pageCount)" : "PDF"
        }
        let number = "Chapter \(currentChapterIndex + 1) of \(chapters.count)"
        let label = chapters[currentChapterIndex].label
        return label.isEmpty ? number : "\(number) — \(label)"
    }

    /// "pp. 42–51" under the chapter label — where the chapter starts and
    /// ends, so the bar doubles as the page readout the old bar carried.
    private var chapterRangeLabel: String? {
        let chapters = self.chapters
        guard !chapters.isEmpty else { return nil }
        let chapter = chapters[currentChapterIndex]
        return chapter.endPage > chapter.startPage
            ? "Pages \(chapter.startPage + 1)–\(chapter.endPage + 1)"
            : "Page \(chapter.startPage + 1)"
    }

    var body: some View {
        // Landscape: PDF pages keep the leading width, playback moves to a
        // trailing rail (per-chapter export rides along as the rail's extra
        // button). The page bar stays at the bottom in both orientations.
        readerLayout
            .navigationTitle(book.title)
            .navigationBarTitleDisplayMode(.inline)
        // Tap the page to hide/show the title + toolbar (immersive reading).
        .toolbar(immersiveBarsHidden ? .hidden : .visible, for: .navigationBar)
        .immersiveTabBar(immersiveBarsHidden)
        .contentShape(Rectangle())
        .onTapGesture {
            Haptics.tap()
            immersiveBarsHidden.toggle()
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    Haptics.tap()
                    toggleForceOCR()
                } label: {
                    // Same glyph either way; tint carries the state (the
                    // reader's other chrome is shape-coded, not color-coded,
                    // and a second icon for one boolean isn't worth the
                    // toolbar width).
                    Image(systemName: "text.viewfinder")
                        .foregroundStyle(forceOCROn ? Color.accentColor : Color.secondary)
                }
                .accessibilityLabel(forceOCROn ? "OCR on — tap to turn off" : "Force OCR — tap to turn on")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showingOutline = true
                } label: {
                    Label("Contents", systemImage: "sidebar.leading")
                }
            }
        }
        .sheet(isPresented: $showingOutline) {
            outlineSheet
        }
        .sheet(isPresented: exportShareBinding) {
            if let url = player.shareURL {
                ShareSheet(items: [url])
            }
        }
        .alert(
            "Export failed",
            isPresented: Binding(
                get: {
                    if case .failed = player.exportState { return true }
                    return false
                },
                set: { if !$0 { player.dismissExportError() } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportErrorMessage ?? "")
        }
        .keepScreenAwake(.pdfReader)
        .onAppear {
            store.markOpened(book)
            readingRecorder.begin(subjectId: book.id.uuidString)
            // The reader has its own player bar — the global mini-player
            // yields while THIS book is the one speaking (editor pattern).
            player.miniPlayerSuppressed = player.nowPlayingBookId == book.id.uuidString
        }
        .onChange(of: player.nowPlayingBookId) { _ in
            player.miniPlayerSuppressed = player.nowPlayingBookId == book.id.uuidString
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active: readingRecorder.begin(subjectId: book.id.uuidString)
            default: readingRecorder.end()
            }
        }
        .onChange(of: showsReadAlong) { active in
            if active {
                loadPlayingChapterOffsets()
            } else {
                returnToSoundingPage()
            }
        }
        // Chapter text changes exactly when auto-advance moves to the next
        // chapter — refresh the offsets for the new unit.
        .onChange(of: player.activeSpeechText) { _ in
            if showsReadAlong {
                loadPlayingChapterOffsets()
            }
        }
        .onChange(of: player.readAlongRange?.lowerBound) { _ in
            trackSoundingPage()
        }
        .onDisappear {
            player.miniPlayerSuppressed = false
            store.updatePosition(book, chapterIndex: currentPage, chapterFraction: 0)
            readingRecorder.end()
        }
    }

    // MARK: - Reader surface (read-along swap + PDF view)

    @ViewBuilder private var readerSurface: some View {
        if showsReadAlong {
            // Tap a paragraph to start speaking from it (2026-10-13, way #2
            // — same contract as the epub reader's read-along).
            ReadAlongView(
                text: player.activeSpeechText ?? "",
                activeRange: player.readAlongRange,
                textScale: appTheme.previewTextScale,
                onTapParagraph: { offset in
                    Haptics.tap()
                    player.playFrom(
                        player.activeSpeechText ?? "",
                        at: offset,
                        book: SpeechPlayer.BookPlaybackRef(
                            id: book.id.uuidString,
                            title: book.title,
                            chapterIndex: chapterForCurrentPage ?? 0
                        )
                    )
                }
            )
        } else {
            GeometryReader { geo in
                ZStack {
                    BookPDFView(
                        url: BooksStore.originalFileURL(book),
                        fitWidth: geo.size.width,
                        startPageIndex: currentPage,
                        onPageChange: handlePageChange,
                        onReady: {
                            pdfView = $0
                            // A fresh surface identity is loading again (the
                            // read-along swap remakes this view on return).
                            pdfLoading = true
                        },
                        onDocumentLoaded: {
                            pdfLoading = false
                            // A jump requested while the document was still
                            // opening lands now.
                            applyPendingPage()
                        },
                        onOutlineLoaded: { outlineRows = $0 },
                        // "Read from here": the reader selected a passage in
                        // the PDF and picked it from the native menu the
                        // selection raised. Only a book with chapters has
                        // speech text to start; without any, the menu keeps
                        // out of PDFKit's way.
                        onReadFromHere: { selection in
                            Task { @MainActor in
                                await readFromHere(selection)
                            }
                        },
                        canReadFromHere: hasChapters
                    )
                    if pdfLoading {
                        ProgressView()
                    }
                }
            }
        }
    }

    private var playerBar: some View {
        BookPlayerBar(
            book: book,
            chapterIndex: chapterForCurrentPage ?? 0,
            player: player,
            onToggle: {
                Task {
                    await BookPlaybackController.shared.togglePlay(
                        book: book,
                        chapterIndex: chapterForCurrentPage ?? 0,
                        // Same rule as the landscape rail: fresh play starts
                        // at the page on screen, a stored bookmark wins when
                        // one exists.
                        from: .page(currentPage)
                    )
                }
            },
            onExport: {
                Task {
                    await BookPlaybackController.shared.exportChapter(
                        book: book,
                        chapterIndex: chapterForCurrentPage ?? 0
                    )
                }
            },
            // The steppers ride the MINIMISED pill (the page/chapter bar is
            // gone while minimised) — same semantics as the bar's own
            // chevrons.
            onStepBack: { goChapter(currentChapterIndex - 1) },
            onStepForward: { goChapter(currentChapterIndex + 1) },
            stepBackEnabled: currentChapterIndex > 0,
            stepForwardEnabled: totalChapters == 0 || currentChapterIndex < totalChapters - 1
        )
    }

    /// Per-chapter WAV export lands in player.shareURL; the sheet shows the
    /// system share panel once it's there (note-export pattern).
    private var exportShareBinding: Binding<Bool> {
        Binding(
            get: { player.shareURL != nil },
            set: { if !$0 { player.shareURL = nil } }
        )
    }

    private var exportErrorMessage: String? {
        if case .failed(let message) = player.exportState { return message }
        return nil
    }

    // MARK: - Page bar

    /// The portrait chapter bar — the EPUB reader's exact shape, on the PDF's
    /// own chapter list (outline / headings / page ranges). Stepping is by
    /// CHAPTER; the chapter's page range rides under the label so the page
    /// readout the old bar carried is not lost. Falls back to the page count
    /// alone when the book resolved no chapters at all.
    private var pageBar: some View {
        VStack(spacing: 0) {
            if totalChapters > 0 {
                HStack(spacing: 16) {
                    Button {
                        Haptics.tap()
                        goChapter(currentChapterIndex - 1)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(currentChapterIndex <= 0)
                    .accessibilityLabel("Previous chapter")

                    Spacer()
                    VStack(spacing: 1) {
                        Text(chapterBarLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let range = chapterRangeLabel {
                            Text(range)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()

                    Button {
                        Haptics.tap()
                        goChapter(currentChapterIndex + 1)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(totalChapters > 0 && currentChapterIndex >= totalChapters - 1)
                    .accessibilityLabel("Next chapter")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            } else {
                HStack {
                    Spacer()
                    Text(pageCount > 0 ? "Page \(currentPage + 1) of \(pageCount)" : "PDF")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        .background(.bar)
    }

    // MARK: - Contents (outline + chapter fallback)

    /// The row the reader should open scrolled to and highlight — the last
    /// entry at or before the visible page (readest's activeHref equivalent,
    /// keyed by page because PDF destinations are the only address we have).
    private var currentOutlineRowID: Int? {
        guard !outlineRows.isEmpty else { return nil }
        let beforeOrAt = outlineRows.prefix { $0.pageIndex <= currentPage }
        guard let last = beforeOrAt.last else { return outlineRows.first?.id }
        return last.id
    }

    /// True when the row has direct children (depth + 1) before the next
    /// sibling — drives the drop-down chevron.
    private func outlineHasChildren(_ id: Int) -> Bool {
        guard let index = outlineRows.firstIndex(where: { $0.id == id }) else { return false }
        let depth = outlineRows[index].depth
        var cursor = index + 1
        while cursor < outlineRows.count, outlineRows[cursor].depth > depth {
            if outlineRows[cursor].depth == depth + 1 { return true }
            cursor += 1
        }
        return false
    }

    /// The outline minus every subtree under a collapsed row. A stack of
    /// collapsed depths: a row is hidden while it sits strictly deeper than
    /// any still-collapsed ancestor.
    private var visibleOutlineRows: [OutlineRow] {
        var collapsedDepths: [Int] = []
        var out: [OutlineRow] = []
        for row in outlineRows {
            while let top = collapsedDepths.last, row.depth <= top {
                collapsedDepths.removeLast()
            }
            if let top = collapsedDepths.last, row.depth > top {
                continue // under a collapsed ancestor
            }
            out.append(row)
            if collapsedOutlineRows.contains(row.id) {
                collapsedDepths.append(row.depth)
            }
        }
        return out
    }

    /// The manifest chapter the visible page sits in — the fallback list's
    /// highlight (and the same data TTS speaks).
    private var currentChapterID: Int? {
        chapters.firstIndex { currentPage >= $0.startPage && currentPage <= $0.endPage }
    }

    /// The Contents sheet: the PDF's own outline as a DROP-DOWN TREE —
    /// entries with children carry a chevron and fold their subtree (user
    /// request; every desktop reader shows outlines this way). All levels
    /// start expanded; depth indentation + page numbers + current highlight
    /// stay. For PDFs without an outline, the resolved TTS chapter list
    /// takes its place — never a dead button.
    private var outlineSheet: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Group {
                    if !outlineRows.isEmpty {
                        List(visibleOutlineRows) { row in
                            HStack(spacing: 6) {
                                Button {
                                    Haptics.tap()
                                    showingOutline = false
                                    jumpOutlineRow(pageIndex: row.pageIndex)
                                } label: {
                                    HStack {
                                        Text(row.label)
                                            .font(.subheadline)
                                            .fontWeight(row.id == currentOutlineRowID ? .semibold : .regular)
                                            .foregroundStyle(row.id == currentOutlineRowID ? Color.accentColor : .primary)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 8)
                                        Text("\(row.pageIndex + 1)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.leading, CGFloat(row.depth) * 14)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if outlineHasChildren(row.id) {
                                    Button {
                                        Haptics.tap()
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            if collapsedOutlineRows.contains(row.id) {
                                                collapsedOutlineRows.remove(row.id)
                                            } else {
                                                collapsedOutlineRows.insert(row.id)
                                            }
                                        }
                                    } label: {
                                        Image(systemName: collapsedOutlineRows.contains(row.id) ? "chevron.right" : "chevron.down")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 26, height: 26)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(collapsedOutlineRows.contains(row.id) ? "Expand section" : "Collapse section")
                                }
                            }
                        }
                    } else if !chapters.isEmpty {
                        List(Array(chapters.enumerated()), id: \.offset) { index, chapter in
                            Button {
                                Haptics.tap()
                                showingOutline = false
                                jumpOutlineRow(pageIndex: chapter.startPage, chapterIndex: index)
                            } label: {
                                HStack {
                                    Text(chapter.label)
                                        .font(.subheadline)
                                        .fontWeight(index == currentChapterID ? .semibold : .regular)
                                        .foregroundStyle(index == currentChapterID ? Color.accentColor : .primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(chapter.endPage > chapter.startPage
                                         ? "pp. \(chapter.startPage + 1)–\(chapter.endPage + 1)"
                                         : "p. \(chapter.startPage + 1)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else {
                        List {
                            Text("This PDF has no outline or chapters.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onAppear {
                    // Open scrolled to where the reader is (readest centers
                    // the active row; the anchor picks whichever is closer).
                    if let id = currentOutlineRowID {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingOutline = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func handlePageChange(pageIndex: Int, pageCount: Int) {
        currentPage = pageIndex
        if pageCount > 0 { self.pageCount = pageCount }
        store.updatePosition(book, chapterIndex: pageIndex, chapterFraction: 0)
    }

    /// Navigates by PAGE INDEX, not by the outline's PDFDestination. The
    /// outline rows were flattened on the background pass that opened the
    /// document, and rows carry only the resolved page index (a destination
    /// kept across documents silently does nothing in PDFKit — the round-5
    /// "TOC taps don't go to the page, in-book links do" report). The page
    /// index is instance-independent; resolving it in the reader's own
    /// document always lands.
    /// Steps to the FIRST page of the chapter at `index` — the EPUB reader's
    /// chapter chevrons, on the PDF's page-range chapters. Clamped, and the
    /// position write follows the page jump so reopening stays put.
    private func goChapter(_ index: Int) {
        let chapters = self.chapters
        guard !chapters.isEmpty else { return }
        let clamped = max(0, min(chapters.count - 1, index))
        guard clamped != currentChapterIndex || currentPage < chapters[clamped].startPage else { return }
        goToPage(chapters[clamped].startPage)
    }

    /// Jumps to a page.
    ///
    /// The jump is QUEUED when the document has not landed yet. The open
    /// runs off main and on a large scanned textbook it takes seconds; a
    /// tap on a Contents row in that window used to be dropped on the floor
    /// — `pdfView` was nil or carried no document — with no error and no
    /// movement, which the user read as "tapping a chapter does nothing"
    /// and "starting from a page I want does not work". The queued jump
    /// runs as soon as the document is ready.
    ///
    /// The POSITION is written even when the jump is queued, so the
    /// persisted place matches the intent — a book closed during the open
    /// still resumes where the user asked to go.
    private func goToPage(_ index: Int) {
        guard index >= 0 else { return }
        // Past the end of the document: refuse rather than persist a
        // position that can never be restored.
        if let document = pdfView?.document, index >= document.pageCount {
            Log.shared.info("PDFContents: page \(index + 1) is past the document's \(document.pageCount) pages — ignored")
            return
        }
        currentPage = index
        store.updatePosition(book, chapterIndex: index, chapterFraction: 0)
        guard let pdfView, let document = pdfView.document,
              index < document.pageCount,
              let page = document.page(at: index) else {
            // The document is still opening — hold the jump and apply it
            // when it lands.
            pendingPage = index
            Log.shared.info("PDFContents: page \(index + 1) queued — the document is still opening")
            return
        }
        pendingPage = nil
        pdfView.go(to: page)
        // A go(to:) issued while the Contents sheet is still animating away
        // can be dropped by PDFKit (the landscape half of the round-6
        // report). Re-issue once the transition has settled — a no-op if the
        // first jump landed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak pdfView] in
            guard let pdfView, pdfView.window != nil, pdfView.currentPage != page else { return }
            pdfView.go(to: page)
        }
    }

    /// A Contents tap. While the read-along surface is up the jump must move
    /// the SPEECH — the reader is looking at the read-along text, not the
    /// hidden PDFView, so only moving the pages changed nothing the user
    /// could see (the "can't jump in reader mode" report). goToPage still
    /// runs: the hidden viewer (and the persisted position) follow, so
    /// returning from read-along lands where the jump went. Without
    /// playback it is the plain viewer jump as before.
    private func jumpOutlineRow(pageIndex: Int, chapterIndex: Int? = nil) {
        goToPage(pageIndex)
        guard showsReadAlong else { return }
        let target = chapterIndex ?? chapterContaining(pageIndex)
        guard let target else { return }
        Task {
            await BookPlaybackController.shared.jumpToChapter(book: book, chapterIndex: target)
        }
    }

    /// The manifest chapter containing `page` — the read-along jump target
    /// for an outline row (whose page may sit mid-chapter). Falls back to
    /// the chapter starting at-or-before the page, mirroring
    /// `currentChapterIndex`'s gap handling.
    private func chapterContaining(_ page: Int) -> Int? {
        if let index = chapters.firstIndex(where: { page >= $0.startPage && page <= $0.endPage }) {
            return index
        }
        return chapters.lastIndex(where: { $0.startPage <= page })
    }

    /// Applies a jump that was requested before the document was ready.
    private func applyPendingPage() {
        guard let pendingPage else { return }
        self.pendingPage = nil
        goToPage(pendingPage)
    }

    // MARK: - Read from here

    /// "Read from here": the reader selected a passage in the PDF and picked
    /// it from the native selection menu — the web reader's twin
    /// (`BookReaderView.readFromHere`), on PDFKit's selection.
    ///
    /// The page the reader sees and the text the engine speaks are not the
    /// same string here either: the engine's is rebuilt column by column and
    /// normalised. So the selection is placed through the chapter's
    /// page-offset sidecar and `SelectionOffsetMapper`, which says how, and
    /// what it falls back to.
    @MainActor
    private func readFromHere(_ selection: SelectionOffsetMapper.PdfTextSelection) async {
        guard let chapterIndex = chapterContaining(selection.pageIndex) else {
            Log.shared.info("PDFReader: read-from-here — page \(selection.pageIndex + 1) is in no chapter")
            return
        }
        guard let text = await BookPlaybackController.shared.chapterText(
            for: book,
            chapterIndex: chapterIndex
        ), !text.isEmpty else {
            Log.shared.info("PDFReader: read-from-here — no speech text for chapter \(chapterIndex)")
            return
        }
        let offsets = await PdfSpeechText.pageOffsets(book: book, chapterIndex: chapterIndex)
        guard let offset = SelectionOffsetMapper.speechOffset(
            pdfSelection: selection,
            pageOffsets: offsets,
            speechText: text
        ) else {
            Log.shared.info("PDFReader: read-from-here — the selection could not be located in the chapter text")
            return
        }
        Haptics.tap()
        player.playFrom(
            text,
            at: offset,
            book: SpeechPlayer.BookPlaybackRef(
                id: book.id.uuidString,
                title: book.title,
                chapterIndex: chapterIndex
            )
        )
    }

    // MARK: - Force OCR

    /// Turns OCR on or off for this book. The flag is per-book and persists,
    /// because "is this document a scan" is a property of the file, not of
    /// the session.
    ///
    /// The cached chapter speech text is dropped as part of the toggle: it
    /// was extracted with the OLD decision (watermark read as text, or real
    /// text OCR'd away), and replaying it would look like the toggle did
    /// nothing. Re-extraction happens on the next play/resume, which is what
    /// the user actually wants to hear.
    private func toggleForceOCR() {
        let newValue = !forceOCROn
        forceOCROn = newValue
        // Merge into the LIVE shelf entry: the reader's `book` snapshot can
        // predate the shelf backfill's chapter list / scan flag, and saving
        // the snapshot wholesale would revert them — and with the chapter
        // list reverted, the visible page falls outside every chapter's
        // range and the chapter stepper answers "the last chapter".
        store.mutate(book) { updated in
            updated.forceOCR = newValue
        }
        for index in 0..<(book.pdfChapters?.count ?? 0) {
            try? FileManager.default.removeItem(
                at: BooksStore.speechTextURL(book, chapterIndex: index)
            )
            try? FileManager.default.removeItem(
                at: BooksStore.speechTextOffsetsURL(book, chapterIndex: index)
            )
        }
        // Vision is not free — tell the user the cost in the log, where
        // device reports can see it.
        Log.shared.info("PDFReader: forced OCR \(newValue ? "ON" : "OFF") for \(book.title); chapter text caches dropped")
    }

    // MARK: - Read-along page tracking

    /// Loads the playing chapter's page-offset sidecar (written when the
    /// chapter's speech text was first extracted).
    private func loadPlayingChapterOffsets() {
        let controller = BookPlaybackController.shared
        guard controller.isBookActive(book) else { return }
        let url = BooksStore.speechTextOffsetsURL(book, chapterIndex: controller.activeChapterIndex)
        Task {
            let offsets = await Task.detached(priority: .utility) { () -> [PdfPageOffset] in
                guard let data = try? Data(contentsOf: url) else { return [] }
                return (try? JSONDecoder().decode([PdfPageOffset].self, from: data)) ?? []
            }.value
            playingPageOffsets = offsets
        }
    }

    /// Records which page the sounding sentence belongs to (no live scroll —
    /// the PDF view is swapped out while read-along shows the text).
    private func trackSoundingPage() {
        guard showsReadAlong, !playingPageOffsets.isEmpty,
              let start = player.readAlongRange?.lowerBound else { return }
        if let page = playingPageOffsets.last(where: { $0.utf16Offset <= start })?.page {
            soundingPage = page
        }
    }

    /// Read-along ended: land the reader on the page that was sounding.
    private func returnToSoundingPage() {
        defer {
            playingPageOffsets = []
            soundingPage = nil
        }
        guard let page = soundingPage, page != currentPage else { return }
        currentPage = page
        if let pdfView, let document = pdfView.document, let target = document.page(at: page) {
            pdfView.go(to: target)
        }
        store.updatePosition(book, chapterIndex: page, chapterFraction: 0)
    }
}

/// One flattened outline row, fileprivate so the representable below can
/// build and carry rows from its background pass. Navigation is by PAGE
/// INDEX only: a `PDFDestination` kept here would belong to whatever
/// document instance produced it, and a destination from another document
/// silently does nothing in PDFKit (the round-5 lesson) — the index is
/// instance-independent and always lands.
fileprivate struct OutlineRow: Identifiable {
    let id: Int
    let label: String
    let depth: Int
    /// 0-based page the entry points at, resolved at flatten time so rows
    /// can show their page number and highlight the current one.
    let pageIndex: Int
}

/// A gesture recognizer that never recognizes. It only WATCHES the touches
/// that reach the PDFView — began, moved, ended — so the reader can tell a
/// press that made a selection from a scroll or a pinch, without taking a
/// touch from PDFKit's own recognizers (selection, scrolling, zooming) or
/// from the SwiftUI tap that toggles the chrome.
///
/// Why that is needed: PDFKit raises its own callout as the finger LIFTS
/// off a new selection (UIKit's text interaction), and an edit menu
/// presented under it is replaced the moment that happens. "Read from
/// here" waits for the lift, then presents — see `Coordinator`.
private final class PDFTouchObserver: UIGestureRecognizer {
    /// A touch went down.
    var onBegan: (() -> Void)?
    /// Every finger is up. `moved`: the touch travelled further than the
    /// slop; `multiple`: more than one finger took part.
    var onEnded: ((_ moved: Bool, _ multiple: Bool) -> Void)?
    /// The touch sequence was taken over — the system (or PDFKit's own
    /// recognizer) cancelled it. This is NOT a lift: the finger may still
    /// be on the screen, so the caller waits longer before it acts.
    var onCancelled: (() -> Void)?

    /// Further than this is a drag, not a press.
    private let slop: CGFloat = 12
    private var active = Set<ObjectIdentifier>()
    private var origin: CGPoint?
    private var moved = false
    private var multiple = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            active.insert(ObjectIdentifier(touch))
        }
        if active.count > 1 {
            multiple = true
        } else if origin == nil, let touch = touches.first, let view {
            moved = false
            multiple = false
            origin = touch.location(in: view)
        }
        onBegan?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let origin, !moved, let touch = touches.first, let view else { return }
        let point = touch.location(in: view)
        if abs(point.x - origin.x) > slop || abs(point.y - origin.y) > slop {
            moved = true
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches, cancelled: true)
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            active.remove(ObjectIdentifier(touch))
        }
        guard active.isEmpty else { return }
        let wasMoved = moved
        let wasMultiple = multiple
        origin = nil
        if cancelled {
            onCancelled?()
        } else {
            onEnded?(wasMoved, wasMultiple)
        }
    }

    override func reset() {
        super.reset()
        active = []
        origin = nil
        moved = false
        multiple = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// PDFKit bridge. THE OPEN RUNS OFF MAIN: `PDFDocument(url:)` is lazy about
/// page *content*, but the container parse itself — cross-reference table,
/// page tree, outline destinations — is synchronous, and on the big scanned
/// textbooks this library carries (hundreds of MB) it stalled the main
/// thread long enough to read as a terminal freeze (the round-7 report:
/// open an audiobook, then open a big PDF → force quit; round 7 detached
/// the outline walk but left THIS open on main, and the freeze survived).
/// makeUIView now returns a responsive empty surface and kicks off ONE
/// background pass that opens the document and flattens the outline on the
/// same thread; the results land on main together. While it runs the
/// reader shows a spinner — the app stays interactive no matter how long
/// PDFKit takes with the file.
private struct BookPDFView: UIViewRepresentable {
    let url: URL
    /// The surface's current width (from the reader's GeometryReader) — the
    /// width-fit scale is derived from it, and a change (rotation, the
    /// landscape rail appearing) re-fits.
    let fitWidth: CGFloat
    let startPageIndex: Int
    var onPageChange: (Int, Int) -> Void
    var onReady: (PDFView) -> Void
    /// Fires when the open pass ends (document or not) — the reader hides
    /// its loading state.
    var onDocumentLoaded: () -> Void
    /// The outline flattened during the same background pass that opened
    /// the document — rows for the Contents sheet, or [] when the PDF has
    /// no resolvable outline.
    var onOutlineLoaded: ([OutlineRow]) -> Void
    /// The reader picked "Read from here" off the native selection menu.
    var onReadFromHere: (SelectionOffsetMapper.PdfTextSelection) -> Void
    /// Whether the book has speech text a selection could start (it has
    /// chapters). False leaves PDFKit's own selection menu alone: with
    /// nothing to add to it, replacing it would only take items away.
    var canReadFromHere: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onPageChange: onPageChange)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        // Pinned (not PDFKit's default near-white): the reader bleeds this
        // exact colour behind the tab bar / status bar, so the canvas and
        // the bleed must be one tone, not two near-matches.
        pdfView.backgroundColor = .systemBackground
        context.coordinator.fitWidth = fitWidth
        context.coordinator.onReadFromHere = onReadFromHere
        context.coordinator.canReadFromHere = canReadFromHere
        context.coordinator.attach(pdfView)
        context.coordinator.load(
            url: url,
            startPageIndex: startPageIndex,
            onLoaded: onDocumentLoaded,
            onOutline: onOutlineLoaded
        )
        DispatchQueue.main.async { [onReady] in
            onReady(pdfView)
        }
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        context.coordinator.onPageChange = onPageChange
        context.coordinator.onReadFromHere = onReadFromHere
        context.coordinator.canReadFromHere = canReadFromHere
        // A background open that landed before this view joined the
        // hierarchy is applied now (see Coordinator.load).
        context.coordinator.applyOpened(startPageIndex: startPageIndex)
        // Width re-fit: the surface's slot changed (rotation, landscape
        // rail) — recompute the scale against the new width. Guarded by a
        // width delta so ordinary state-driven updates don't touch the
        // scale, and a manual zoom survives until the surface itself
        // changes shape.
        let coordinator = context.coordinator
        if abs(fitWidth - coordinator.fitWidth) > 0.5 {
            coordinator.fitWidth = fitWidth
            if pdfView.document != nil {
                Self.applyWidthFit(pdfView, width: fitWidth)
            }
        }
    }

    /// Opens `url` and flattens its outline tree depth-first — ON ONE
    /// THREAD, end to end. The old shape had two defects at once: the open
    /// ran on main (makeUIView) and a SECOND document instance was opened
    /// on a detached task for the outline walk, so a big textbook paid the
    /// container parse twice concurrently. Walking the single instance
    /// before it reaches the view keeps every PDFKit touch single-threaded
    /// (PDFDocument is documented thread-safe, but PDFPage is not — the
    /// walk stops before the view's main-thread rendering begins). Walks
    /// via numberOfChildren/child(at:) — this SDK's PDFOutline has no
    /// `children` array (CI-caught). Entries whose destination does not
    /// resolve to a page are skipped: every row must be navigable.
    ///
    /// The document and the outline are two independent results. A PDF with
    /// no outline (every scanned book, most page-scan dumps) returns
    /// `(document, [])` — returning nil here was the "book opens blank" bug:
    /// the caller's `guard let opened` then skipped `pdfView.document =
    /// …` for exactly those files, leaving a white page while TTS (which
    /// opens its own PDFDocument) kept working.
    fileprivate static func openWithOutline(url: URL) -> (document: PDFDocument, rows: [OutlineRow])? {
        guard let document = PDFDocument(url: url) else { return nil }
        var rows: [OutlineRow] = []
        guard document.pageCount > 0, let root = document.outlineRoot else {
            return (document, rows)
        }
        func walk(_ outline: PDFOutline, depth: Int) {
            if let dest = outline.destination, let page = dest.page {
                let index = document.index(for: page)
                if index >= 0, index < document.pageCount {
                    rows.append(OutlineRow(
                        id: rows.count,
                        label: outline.label ?? "Untitled",
                        depth: depth,
                        pageIndex: index
                    ))
                }
            }
            for index in 0..<outline.numberOfChildren {
                if let child = outline.child(at: index) {
                    walk(child, depth: depth + 1)
                }
            }
        }
        for index in 0..<root.numberOfChildren {
            if let child = root.child(at: index) {
                walk(child, depth: 0)
            }
        }
        return (document, rows)
    }

    /// Width-fit: the page's width fills the surface — what every reader
    /// defaults to on a phone. PDFKit's own autoScales fits the WHOLE page
    /// instead, which on a portrait screen leaves dead margins down both
    /// sides (the user's report). autoScales goes OFF so PDFKit stops
    /// re-fitting the whole page on every layout, and pinch-zoom still
    /// works on top of the chosen scale; a surface width change re-fits
    /// (see updateUIView).
    fileprivate static func applyWidthFit(_ pdfView: PDFView, width: CGFloat) {
        guard width > 0,
              let document = pdfView.document,
              document.pageCount > 0,
              let first = document.page(at: 0) else { return }
        let pageWidth = first.bounds(for: .cropBox).width
        guard pageWidth > 0 else { return }
        let scale = width / pageWidth
        pdfView.minScaleFactor = scale * 0.5
        pdfView.maxScaleFactor = scale * 6
        pdfView.scaleFactor = scale
        pdfView.autoScales = false
    }

    final class Coordinator: NSObject, UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
        var onPageChange: (Int, Int) -> Void
        /// "Read from here" off the selection menu — the READER owns the
        /// playback (it knows the book and its chapters); the view only
        /// reports WHAT was selected.
        var onReadFromHere: (SelectionOffsetMapper.PdfTextSelection) -> Void = { _ in }
        /// False keeps the selection menu out of PDFKit's way (the book has
        /// no speech text to start).
        var canReadFromHere = true
        /// The surface width the current scale was fitted against (set by
        /// makeUIView, refreshed by updateUIView).
        var fitWidth: CGFloat = 0
        private var observer: NSObjectProtocol?
        private weak var pdfView: PDFView?
        private var loadTask: Task<Void, Never>?

        // MARK: - The native selection menu

        /// The selection-changed observer.
        private var selectionObserver: NSObjectProtocol?
        /// The menu's interaction — it can present a menu ON DEMAND, which
        /// is the only way to put "Read from here" over a PDF selection
        /// (PDFKit's own callout is UIKit's text interaction, and its
        /// delegate is readonly: there is no public hook for adding an
        /// item to it).
        private var selectionMenu: UIEditMenuInteraction?
        /// The clear view the interaction lives on. It does not intercept
        /// touches, so PDFKit's own recognizers still get every one.
        private var menuAnchor: UIView?
        /// Where the menu points — the selection's rect in the anchor's
        /// coordinate space.
        private var menuTargetRect: CGRect = .null
        /// The touch observer — it only WATCHES the touches.
        private var touchObserver: PDFTouchObserver?
        /// When our menu was dismissed. A tap that dismisses it must not
        /// raise it again.
        private var lastMenuDismissal: Date?
        /// Whether the selection changed since the current touch went down.
        private var selectionChangedDuringTouch = false
        /// When the selection last changed at all — a selection older than
        /// `selectionFreshness` is not what the reader just chose.
        private var lastSelectionChange: Date?
        /// The pending menu presentation.
        private var pendingPresentation: Task<Void, Never>?

        /// How long after the finger lifts the menu waits before it goes up.
        ///
        /// PDFKit raises its own callout as the finger LIFTS (UIKit's text
        /// interaction), and an edit menu presented UNDER it is replaced by
        /// it. So ours waits for the callout to settle and then goes on
        /// top.
        private static let menuDelay = 0.3
        /// A cancelled touch is not a lift — the finger may still be down,
        /// and PDFKit's callout comes later. The menu waits longer there.
        private static let cancelledTouchDelay = 0.8
        /// A presentation this soon after our own menu was dismissed is the
        /// tap that dismissed it, not a new selection.
        private static let dismissalGuard = 0.6
        /// A selection older than this is not what the reader just chose.
        private static let selectionFreshness = 2.0

        init(onPageChange: @escaping (Int, Int) -> Void) {
            self.onPageChange = onPageChange
            // The coordinator is an NSObject because both of its delegates
            // (UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate)
            // are class-bound.
            super.init()
        }

        func attach(_ pdfView: PDFView) {
            self.pdfView = pdfView
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self] _ in
                self?.report()
            }
            selectionObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewSelectionChanged,
                object: pdfView,
                queue: .main
            ) { [weak self] _ in
                self?.selectionChanged()
            }
            installSelectionMenu(in: pdfView)
            installTouchObserver(on: pdfView)
        }

        /// One background pass: open + outline walk, then a single
        /// main-actor delivery. The main turn is uninterruptible (assign →
        /// go(to:) → callbacks with no await between), so no runloop turn
        /// can deliver a page-changed notification for page 0 between the
        /// document landing and the saved page being applied — the saved
        /// position can't be overwritten by the initial report.
        ///
        /// The delivery does NOT require the view to be in a window: a
        /// background open on a large scanned book lands AFTER SwiftUI has
        /// called makeUIView but BEFORE the view joins the hierarchy, and the
        /// old `pdfView.window != nil` guard threw that result away — the
        /// surface stayed white forever while TTS (which opens its own
        /// PDFDocument) kept working. That is the "PDFs don't display" report:
        /// the big TOC-less page dumps are exactly the ones slow enough to
        /// lose that race. `applyOpened` re-applies the result if the first
        /// delivery arrived too early.
        func load(
            url: URL,
            startPageIndex: Int,
            onLoaded: @escaping () -> Void,
            onOutline: @escaping ([OutlineRow]) -> Void
        ) {
            loadTask?.cancel()
            loadTask = Task.detached(priority: .userInitiated) { [weak self] in
                let opened = BookPDFView.openWithOutline(url: url)
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    // The loading state clears whatever happened — a document
                    // that never lands must not leave the spinner up forever.
                    onLoaded()
                    guard let self else { return }
                    self.opened = opened
                    self.applyOpened(startPageIndex: startPageIndex)
                    onOutline(opened?.rows ?? [])
                }
            }
        }

        /// The open result, kept so a delivery that arrived before the view
        /// joined the hierarchy can be re-applied.
        fileprivate var opened: (document: PDFDocument, rows: [OutlineRow])?

        /// Puts the opened document in the view (once) and applies the saved
        /// page. No-ops when there is nothing to show, or the document is
        /// already in place.
        func applyOpened(startPageIndex: Int) {
            guard let opened,
                  let pdfView,
                  pdfView.document !== opened.document else { return }
            pdfView.document = opened.document
            // Width-fit BEFORE the saved-page jump, so go(to:) lands on a page
            // already at its final scale.
            BookPDFView.applyWidthFit(pdfView, width: fitWidth)
            if startPageIndex > 0,
               startPageIndex < opened.document.pageCount,
               let page = opened.document.page(at: startPageIndex) {
                pdfView.go(to: page)
            }
            self.opened = nil
        }

        private func report() {
            guard let pdfView, let document = pdfView.document else { return }
            let index = pdfView.currentPage.map { document.index(for: $0) } ?? 0
            onPageChange(index, document.pageCount)
        }

        // MARK: - The native selection menu

        /// The menu's anchor: a clear view pinned to the PDFView's edges
        /// that does not intercept touches, carrying the interaction. The
        /// menu can then only ever appear because WE present it, and
        /// PDFKit's own recognizers still get every touch — a long press on
        /// an annotation, a link or a page stays PDFKit's business.
        ///
        /// PDFView is a plain UIView (its scrolling happens in an internal
        /// scroll view), so a child pinned to its edges sits over the pages
        /// and stays there.
        private func installSelectionMenu(in pdfView: PDFView) {
            let anchor = UIView(frame: pdfView.bounds)
            anchor.isUserInteractionEnabled = false
            anchor.backgroundColor = .clear
            let menu = UIEditMenuInteraction(delegate: self)
            anchor.addInteraction(menu)
            pdfView.addSubview(anchor)
            // The anchor is pinned, not sized from its frame: the PDFView is
            // born with a zero frame, and an autoresizing mask from zero
            // stays zero.
            anchor.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                anchor.leadingAnchor.constraint(equalTo: pdfView.leadingAnchor),
                anchor.trailingAnchor.constraint(equalTo: pdfView.trailingAnchor),
                anchor.topAnchor.constraint(equalTo: pdfView.topAnchor),
                anchor.bottomAnchor.constraint(equalTo: pdfView.bottomAnchor)
            ])
            selectionMenu = menu
            menuAnchor = anchor
        }

        /// The touch observer: it NEVER recognizes, so PDFKit's own
        /// recognizers keep every touch. It only watches them, so the reader
        /// can tell a press that made a selection from a scroll or a pinch.
        private func installTouchObserver(on pdfView: PDFView) {
            let observer = PDFTouchObserver()
            observer.delegate = self
            observer.cancelsTouchesInView = false
            observer.onBegan = { [weak self] in
                self?.touchBegan()
            }
            observer.onEnded = { [weak self] moved, multiple in
                self?.touchEnded(moved: moved, multiple: multiple)
            }
            observer.onCancelled = { [weak self] in
                self?.touchCancelled()
            }
            pdfView.addGestureRecognizer(observer)
            touchObserver = observer
        }

        /// A touch went down: whatever selection it makes is news.
        private func touchBegan() {
            selectionChangedDuringTouch = false
        }

        /// The press ended — the finger lifted. A press that moved (a
        /// scroll) or took more than one finger (a pinch) made no
        /// selection, so the menu stays down.
        private func touchEnded(moved: Bool, multiple: Bool) {
            guard !moved, !multiple else { return }
            scheduleMenuPresentation(after: Self.menuDelay)
        }

        /// The touch sequence was taken over. That is not a lift — the
        /// finger may still be on the screen — so the menu waits longer,
        /// for the lift to have happened and PDFKit's callout to have gone
        /// up underneath it.
        private func touchCancelled() {
            guard selectionChangedDuringTouch else { return }
            scheduleMenuPresentation(after: Self.cancelledTouchDelay)
        }

        /// PDFKit's selection changed: a new selection was made, or the old
        /// one went away.
        private func selectionChanged() {
            selectionChangedDuringTouch = true
            lastSelectionChange = Date()
            if pdfView?.currentSelection == nil {
                menuTargetRect = .null
            }
        }

        /// Waits, then raises the menu over the selection.
        private func scheduleMenuPresentation(after seconds: Double) {
            pendingPresentation?.cancel()
            pendingPresentation = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.presentSelectionMenuIfNeeded()
            }
        }

        /// Raises the menu over the current selection — if there is one, and
        /// if this press is the one that made it.
        private func presentSelectionMenuIfNeeded() {
            guard canReadFromHere, let pdfView else { return }
            guard let selection = pdfView.currentSelection else { return }
            // The selection must be the one the reader just made: an older
            // one PDFKit kept around must not raise the menu on a plain tap.
            guard let lastSelectionChange,
                  Date().timeIntervalSince(lastSelectionChange) < Self.selectionFreshness else { return }
            // A tap that dismissed our menu must not raise it again.
            if let lastMenuDismissal,
               Date().timeIntervalSince(lastMenuDismissal) < Self.dismissalGuard,
               !selectionChangedDuringTouch {
                return
            }
            guard let page = preferredPage(for: selection, in: pdfView) else { return }
            let rect = pdfView.convert(selection.bounds(for: page), from: page)
            guard !rect.isNull, !rect.isEmpty else { return }
            menuTargetRect = menuAnchor?.convert(rect, from: pdfView) ?? rect
            let configuration = UIEditMenuConfiguration(
                identifier: nil,
                sourcePoint: CGPoint(x: menuTargetRect.midX, y: menuTargetRect.midY)
            )
            selectionMenu?.presentEditMenu(with: configuration)
        }

        /// The page the menu points at: the page on screen, if the
        /// selection is on it, else the selection's first page.
        private func preferredPage(for selection: PDFSelection, in pdfView: PDFView) -> PDFPage? {
            if let current = pdfView.currentPage,
               selection.pages.contains(where: { $0 === current }) {
                return current
            }
            return selection.pages.first
        }

        /// The selection as the mapper needs it — read off the selection as
        /// the menu item is TAPPED (the menu's own selection is the truth:
        /// one reported earlier is stale the moment the handles move).
        private func snapshotForCurrentSelection() -> SelectionOffsetMapper.PdfTextSelection? {
            guard let pdfView,
                  let document = pdfView.document,
                  let selection = pdfView.currentSelection,
                  let page = preferredPage(for: selection, in: pdfView) else { return nil }
            let indexInSelection = selection.pages.firstIndex { $0 === page }
            let range = indexInSelection.map { selection.range(at: $0, on: page) }
            // PDFKit reports "no range" as NSNotFound.
            var location: Int?
            if let range, range.location != NSNotFound {
                location = range.location
            }
            return SelectionOffsetMapper.PdfTextSelection(
                text: selection.string ?? "",
                pageText: page.string ?? "",
                pageIndex: document.index(for: page),
                location: location,
                readingOrderFraction: readingOrderFraction(of: selection, on: page)
            )
        }

        /// Where the selection sits in the page's READING order, 0 (first)
        /// to 1 (last) — the order the engine reads the page in: top to
        /// bottom, the left column before the right. It is what tells two
        /// occurrences of one word apart.
        ///
        /// PDF space has its origin at the BOTTOM left, so "down the page"
        /// is measured from the top edge. A two-column page is split at
        /// its gutter by the very test the speech text was built with
        /// (`PdfText.columnSplit`), so the column tells the two halves
        /// apart.
        private func readingOrderFraction(of selection: PDFSelection, on page: PDFPage) -> Double? {
            let pageBounds = page.bounds(for: .mediaBox)
            guard pageBounds.height > 0 else { return nil }
            let bounds = selection.bounds(for: page)
            guard !bounds.isNull, !bounds.isEmpty else { return nil }
            let vertical = min(max(Double((pageBounds.maxY - bounds.midY) / pageBounds.height), 0), 1)
            let lines = PdfText.lines(of: page)
            if let split = PdfText.columnSplit(page: page, lines: lines) {
                // The gutter is the boundary between the two columns: a
                // selection left of it is in the first half, one right of
                // it in the second.
                if bounds.midX < split.left.maxX {
                    return vertical / 2
                }
                return 0.5 + vertical / 2
            }
            return vertical
        }

        // MARK: UIEditMenuInteractionDelegate

        /// The menu at the selection.
        ///
        /// PDFKit's own callout is UIKit's text interaction, and there is no
        /// public hook for adding an item to it — so ours is raised OVER it
        /// instead. That means this menu has to carry Copy itself: the
        /// callout underneath may never be seen, and the reader must still
        /// be able to copy the passage.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            // The menu is ALWAYS offered, and "Read from here" is ALWAYS
            // in it. The old code returned nil unless there was a current
            // selection AND the book had chapters — so the item appeared
            // and disappeared with the selection, and the reader saw
            // PDFKit's own callout (which has no "Read from here" at all)
            // whenever ours was not raised. A menu item that vanishes
            // reads as "the selection is broken"; the note editor's menu
            // solved the same problem by keeping the item and GREYING it
            // when there is nothing to act on.
            let selection = pdfView?.currentSelection
            let canRead = canReadFromHere && selection != nil
            // `UIMenuElement.title` is NONNULL (a plain String, not an
            // optional) — `UIMenu`'s own title is the nullable one.
            let extras = suggestedActions.filter {
                !$0.title.localizedCaseInsensitiveContains("copy")
            }
            return UIMenu(title: "", children: extras + [
                UIAction(
                    title: String(localized: "Read from here"),
                    image: UIImage(systemName: "play.circle"),
                    attributes: canRead ? [] : [.disabled]
                ) { [weak self] _ in
                    guard let self, let selection = self.snapshotForCurrentSelection() else { return }
                    self.onReadFromHere(selection)
                },
                UIAction(
                    title: String(localized: "Copy"),
                    image: UIImage(systemName: "doc.on.doc"),
                    attributes: selection == nil ? [.disabled] : []
                ) { [weak self] _ in
                    guard let self else { return }
                    UIPasteboard.general.string = self.pdfView?.currentSelection?.string
                }
            ])
        }

        /// Where the menu points: the selection's own rect in the
        /// interaction's view, so the arrow lands on the selected passage
        /// and not on the middle of the screen. `CGRect.null` (the default
        /// before a selection) tells UIKit to use its own centred rect.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            targetRectFor configuration: UIEditMenuConfiguration
        ) -> CGRect {
            menuTargetRect
        }

        /// The menu is gone. A tap that dismissed it must not raise it
        /// again, so the time is stamped.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            willDismissMenuFor configuration: UIEditMenuConfiguration,
            animator: UIEditMenuInteractionAnimating
        ) {
            lastMenuDismissal = Date()
            menuTargetRect = .null
        }

        // MARK: UIGestureRecognizerDelegate

        /// The touch observer watches; it never competes. It has to be
        /// allowed to see the touches alongside PDFKit's own recognizers.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            if let selectionObserver {
                NotificationCenter.default.removeObserver(selectionObserver)
            }
            pendingPresentation?.cancel()
            loadTask?.cancel()
        }
    }
}
