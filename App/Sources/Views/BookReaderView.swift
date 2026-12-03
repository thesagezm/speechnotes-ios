import SwiftUI
import WebKit
import SpeechLogic

/// The prose of the sections the engine has rendered, by section index. The
/// engine reports a section's text as it loads; the voice reads the page
/// the reader is looking at — no second parse of the book, no stale copy
/// on disk.
final class ReaderSectionTexts {
    private var texts: [Int: String] = [:]
    func set(_ text: String, for index: Int) { texts[index] = text }
    func text(for index: Int) -> String? { texts[index] }
}

/// The EPUB reader: vendored epub.js in a single WKWebView (BookWebView),
/// chapter-paged scroll flow. TOC and appearance are native sheets; position
/// (chapter + scroll fraction) persists to the book's manifest so reopening
/// a book resumes where it left off. TTS rides on top of this later — the
/// chapter text pipeline hooks into the same bridge.
struct BookReaderView: View {
    let book: Book
    let store: BooksStore
    @EnvironmentObject private var player: SpeechPlayer
    @EnvironmentObject private var appTheme: AppTheme

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var webView: WKWebView?
    /// Visual reading time — begins with the reader, pauses on background,
    /// folds into StatsStore every 30 s.
    @State private var readingRecorder = StatsRecorder(kind: .reading)
    @State private var chapterIndex: Int
    @State private var chapterFraction: Double
    @State private var totalChapters: Int
    @State private var toc: [BookTocEntry] = []
    /// The engine's prose for every section it has rendered — the speech
    /// text of an engine-rendered book, read from the page on screen.
    @State private var sectionTexts = ReaderSectionTexts()
    /// Collapsed TOC row offsets (drop-down tree, round 6).
    @State private var collapsedTocRows: Set<Int> = []

    /// One TOC row: the entry plus its offset in the full list (identity for
    /// List, and the anchor the collapse state keys on). List needs
    /// Identifiable data — the tuple I used first picked the wrong overload
    /// and failed to compile on CI.
    private struct TocRow: Identifiable {
        let offset: Int
        let entry: BookTocEntry
        var id: Int { offset }
    }
    @State private var showingTOC = false
    @State private var showingAppearance = false
    @State private var errorMessage: String?
    /// True once the web book reported its first relocated event — the
    /// loading veil hides the un-themed (black) webview until then.
    @State private var bookLoaded = false
    @AppStorage("bookReaderTheme") private var theme = "light"
    @AppStorage("bookReaderFontSize") private var fontSize = 100.0
    // Appearance v2 (1.7.2) — the same keys ReaderAppearance.load() reads.
    @AppStorage("bookReaderFlow") private var flow = "scrolled"
    @AppStorage("bookReaderFont") private var font = "book"
    @AppStorage("bookReaderLineHeight") private var lineHeight = 1.6
    @AppStorage("bookReaderParaSpacing") private var paraSpacing = 0.0
    @AppStorage("bookReaderLetterSpacing") private var letterSpacing = 0.0
    @AppStorage("bookReaderMargin") private var margin = 16
    @AppStorage("bookReaderRespectStyles") private var respectStyles = false
    @AppStorage("bookReaderAutoScroll") private var autoScroll = false
    @AppStorage("bookReaderAutoScrollSpeed") private var autoScrollSpeed = 40.0
    // Page-turn interaction (v1.7.2, Anx-style choice). Same keys
    // ReaderAppearance.load() reads.
    @AppStorage("bookReaderTapTurn") private var tapTurn = true
    @AppStorage("bookReaderSwipeTurn") private var swipeTurn = true
    @AppStorage("bookReaderTapInverted") private var tapInverted = false
    /// Bumped when the page flow (scroll/pages) changes — epub.js flow is
    /// fixed at rendition creation, so switching rebuilds the shell webview
    /// with the new query param; position survives via the CFI bridge.
    @State private var reloadToken = 0
    @AppStorage("readAlongEnabled") private var readAlongEnabled = true
    /// While THIS book speaks (and read-along is on) the webview surface
    /// swaps to the native ReadAlongView — the exact pattern the note editor
    /// uses, driven by the same SpeechPlayer signals.
    private var showsReadAlong: Bool {
        readAlongEnabled
            && player.readAlongActive
            && player.nowPlayingBookId == book.id.uuidString
    }
    /// The chapter whose position was last written to the manifest —
    /// relocated fires on every scroll tick; only chapter changes persist.
    @State private var persistedChapter: Int
    /// Last CFI the webview reported — persisted alongside the chapter
    /// index so reopening lands mid-chapter (M20 fix).
    @State private var lastKnownCFI: String?
    /// A chapter jump the webview could not run yet because the book was
    /// still opening. Retried once the rendition is up — dropping it was
    /// the "the next/previous buttons do nothing" report.
    @State private var pendingJump: Int?
    /// The chapter the reader was on BEFORE a jump that has not landed —
    /// the position to fall back to if the jump fails for good.
    @State private var pendingJumpFrom: Int?

    init(book: Book, store: BooksStore) {
        self.book = book
        self.store = store
        let saved = book.position
        _chapterIndex = State(initialValue: saved?.chapterIndex ?? 0)
        _chapterFraction = State(initialValue: saved?.chapterFraction ?? 0)
        _persistedChapter = State(initialValue: saved?.chapterIndex ?? -1)
        _lastKnownCFI = State(initialValue: saved?.cfi)
        _totalChapters = State(initialValue: book.spineCount ?? 0)
    }

    /// Tap-to-hide chrome — PER-SURFACE storage (round 5): the epub webview
    /// swallows SwiftUI taps, so this reader could never un-hide a bar that
    /// another surface (note editor) had hidden under the old app-wide key.
    /// The toggle now arrives from the webview's own JS (chromeTap) and this
    /// state belongs to this reader alone.
    @AppStorage("immersiveBars.epub") private var immersiveBarsHidden = false
    /// Portrait bottom controls collapsed to the Notes-style pill (shared
    /// with the PDF + audiobook readers).
    @AppStorage("bookBarMinimized") private var bookBarMinimized = false

    /// Reader surface + playback controls, arranged per orientation.
    ///
    /// Rotation smoothness: the two arrangements share ONE GeometryReader and
    /// ONE content identity — only the controls child and the chapter bar's
    /// position change. The content (webview / read-along) never unmounts, so
    /// it keeps its scroll position and its render; the controls cross-arrange
    /// under an explicit animation instead of being rebuilt as a different
    /// container type. (A VStack→HStack swap is a structural change SwiftUI
    /// cannot interpolate — the janky rotation the device reported.)
    @ViewBuilder
    private var readerLayout: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            ZStack(alignment: .bottom) {
                if landscape {
                    // Round 6: the bottom chapter band is GONE in landscape —
                    // it covered the page it named (user request). Stepping
                    // and the TOC live in the toolbar; the rail carries
                    // playback.
                    HStack(spacing: 0) {
                        readerSurface
                            // Leading column is the flexible one — the rail's
                            // width is a promise (see PlaybackRail.body). The
                            // book readers' leading children take the width
                            // they are offered, so this is belt-and-braces for
                            // the note editor's failure mode rather than a
                            // fix the books need.
                            .layoutPriority(-1)
                        railPlayerBar
                            .layoutPriority(1)
                    }
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    // Books-UI round (2026-10-26): the note editor's exact
                    // mechanism — the controls FLOAT over the book via
                    // safeAreaInset instead of reserving a VStack row, so
                    // the chapter text runs behind the minimised pill. The
                    // webview's own scroll insets still park the chapter's
                    // last lines above the chrome: the surface shows
                    // through the bars while scrolling, and content rests
                    // readable above them at the end of the chapter.
                    readerSurface
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            VStack(spacing: 0) {
                                // 2026-10-25 device feedback: the chapter
                                // bar used to survive the minimise, leaving
                                // the next/previous controls and the chapter
                                // number stacked above the collapsed pill.
                                // While minimised the bar is GONE (the
                                // steppers ride the pill itself).
                                if !bookBarMinimized {
                                    chapterBar
                                }
                                playerBar
                            }
                        }
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: landscape)
            // The fill behind the tab bar (and behind the status bar while
            // the chrome is hidden) is the BOOK's page colour, not a system
            // slab — the user's "that solid background behind the tabs bar
            // should show the ebook". The colour bleeds to the physical
            // bottom of the screen; the CONTENT does not follow (the
            // webview's frame and its scroll insets are untouched, so a
            // chapter never ends trapped behind the bars). In paginated flow
            // reader.js shrinks the column container by the same inset so
            // the page's last lines stay clear of the floating transport.
            .background(
                pageColor.ignoresSafeArea(edges: immersiveBarsHidden ? .all : .bottom)
            )
        }
    }

    /// Trailing rail for landscape — the book twin of the note editor's rail.
    /// The chapter stepper rides the rail too (v1.7.2): portrait keeps its
    /// bottom chapter bar, landscape has none, and the user asked for
    /// prev/next there as well.
    private var railPlayerBar: some View {
        PlaybackRail(
            action: PlaybackRail.Action(
                onChangeVoice: nil,
                onTogglePlay: {
                    Task {
                        await BookPlaybackController.shared.togglePlay(
                            book: book,
                            chapterIndex: chapterIndex,
                            // A fresh play starts where the webview is (its
                            // scroll fraction within the chapter); a stored
                            // bookmark for the chapter still wins — the
                            // player decides between the two.
                            from: .fraction(chapterFraction)
                        )
                    }
                },
                onStop: { player.stop() },
                onToggleReadAlong: { readAlongEnabled.toggle() },
                readAlongOn: readAlongEnabled,
                rate: player.rateMultiplier,
                onRateChange: { player.rateMultiplier = $0 },
                onStepBack: { goChapter(chapterIndex - 1) },
                onStepForward: { goChapter(chapterIndex + 1) },
                stepLabel: totalChapters > 0 ? "Ch \(chapterIndex + 1)/\(totalChapters)" : nil,
                stepBackEnabled: chapterIndex > 0,
                stepForwardEnabled: totalChapters == 0 || chapterIndex < totalChapters - 1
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
            isSpeaking: chapterIsActive && player.state == .speaking
        )
    }

    private var chapterIsActive: Bool {
        player.nowPlayingBookId == book.id.uuidString
    }

    var body: some View {
        // Landscape: the reader keeps the leading width and the playback
        // controls move to a trailing rail (user request — controls on the
        // side, not top/bottom). The chapter stepper stays at the bottom in
        // both orientations: it is navigation, not playback.
        readerLayout
            .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        // Tap the page to hide/show the title + toolbar (immersive reading).
        // The tap comes from the webview's JS (a WKWebView swallows SwiftUI
        // gestures, which is exactly why the bar could never be un-hidden);
        // epub.js link handling is untouched — taps on links never report.
        .toolbar(immersiveBarsHidden ? .hidden : .visible, for: .navigationBar)
        .immersiveTabBar(immersiveBarsHidden)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    Haptics.tap()
                    // The sheet opens FOLDED: every group that is not on
                    // the path to the chapter the reader is in starts
                    // closed, and that path starts open. A textbook's
                    // contents is thousands of rows — opening it fully
                    // expanded is the "flat wall of sections" the Linux
                    // reader fixed.
                    collapsedTocRows = defaultCollapsedTocRows()
                    showingTOC = true
                } label: {
                    Label("Contents", systemImage: "sidebar.leading")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showingAppearance = true
                } label: {
                    Label("Appearance", systemImage: "textformat.size")
                }
            }
        }
        .sheet(isPresented: $showingTOC) {
            tocSheet
        }
        .sheet(isPresented: $showingAppearance) {
            appearanceSheet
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
        .alert(
            "Couldn't open book",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "Unknown error.")
        }
        .keepScreenAwake(.epubReader)
        .onAppear {
            store.markOpened(book)
            readingRecorder.begin(subjectId: book.id.uuidString)
            // The manifest TOC (parsed from the epub's own nav/NCX) carries
            // nesting DEPTH for the drop-down tree; the epub.js webview toc
            // is flat. Seed from the manifest and keep it when present.
            if toc.isEmpty { toc = book.toc ?? [] }
            // The reader shows its own player bar — the global mini-player
            // yields while THIS book is the one speaking (editor pattern).
            player.miniPlayerSuppressed = player.nowPlayingBookId == book.id.uuidString
            // The engine's section texts are the speech text of an
            // engine-rendered book: the voice reads the page on screen.
            let texts = sectionTexts
            let bookID = book.id
            BookPlaybackController.shared.bindLiveSectionText { id, index in
                id == bookID ? texts.text(for: index) : nil
            }
        }
        .onChange(of: player.nowPlayingBookId) { _ in
            player.miniPlayerSuppressed = player.nowPlayingBookId == book.id.uuidString
        }
        .onChange(of: scenePhase) { phase in
            // Background = not reading (the recorder's Task freezes anyway);
            // return = resume the same book's fold stream.
            switch phase {
            case .active:
                readingRecorder.begin(subjectId: book.id.uuidString)
            case .background:
                // Flush the mid-chapter write BEFORE the app is suspended.
                // `onDisappear` does not fire when the app is backgrounded,
                // and the throttle window can swallow the last scroll — so
                // without this the exact spot is lost on exactly the exit
                // the reader does when they put the phone down.
                flushCFIPersist()
                readingRecorder.end()
            default:
                readingRecorder.end()
            }
        }
        .onDisappear {
            player.miniPlayerSuppressed = false
            // The live section texts go with the reader — the engine is
            // asked for a section's text instead.
            BookPlaybackController.shared.clearLiveSectionText()
            // Flush the throttled mid-chapter write — the exact spot must
            // not be lost because the reader closed inside the throttle
            // window.
            flushCFIPersist()
            readingRecorder.end()
            // Deliberately NO readerDestroy() here: onDisappear fires on every
            // TAB SWITCH, and destroying the rendition blanked the book the
            // moment the user left the tab (the "EPUB text disappears" report)
            // with nothing to re-open it on return. The WKWebView and its whole
            // JS heap are reclaimed when the reader is popped, so the explicit
            // teardown bought nothing on the dismissal path either.
        }
    }

    // MARK: - Reader surface (read-along swap + webview + veil)

    /// While this book speaks with read-along on, the webview surface swaps
    /// to the native ReadAlongView (the editor's exact pattern). The native
    /// surface carries its own chrome toggle — the JS tap only covers the
    /// webview.
    private var readerSurface: some View {
        Group {
            if showsReadAlong {
                // Tap a paragraph to start speaking from it (2026-10-13, way
                // #2): the book's speech text IS player.activeSpeechText
                // (BookPlaybackController cached + sanitized the chapter), so
                // the row offset feeds playFrom directly and the book ref
                // keeps the chapter chain + lock-screen dressing intact.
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
                                chapterIndex: chapterIndex
                            )
                        )
                    }
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    Haptics.tap()
                    immersiveBarsHidden.toggle()
                }
            } else {
                webSurface
            }
        }
    }

    private var webSurface: some View {
        BookWebView(
            book: book,
            startChapter: chapterIndex,
            appearance: ReaderAppearance.load(),
            // lastKnownCFI (not the manifest value): it is one relocation
            // fresher, which is exactly what a flow-switch reload needs to
            // land the user back where they were — and identical to the
            // manifest value on first open.
            startCFI: lastKnownCFI,
            onRelocated: handleRelocated,
            onTOC: { entries in
                // An engine-rendered book takes the ENGINE's contents: the
                // manifest's rows can be stale or off by one (the pages
                // pipeline's cover offset), while the engine's rows are
                // resolved against the very sections the reader shows. The
                // epub path keeps the manifest's rows (they carry the
                // nesting depth the flat runtime TOC lacks).
                if book.rendersWithFoliate {
                    toc = entries
                } else if (book.toc ?? []).isEmpty {
                    toc = entries
                }
            },
            onError: { errorMessage = $0 },
            onBook: { title, author, sectionCount, entries in
                // The engine's report on the book it opened: its chaptering
                // and its contents are the truth now.
                if sectionCount > 0 { totalChapters = sectionCount }
                if !entries.isEmpty { toc = entries }
                // …and the manifest learns them, so the shelf, the next
                // session and the TTS chain speak the same chaptering.
                store.mutate(book) { updated in
                    if !title.isEmpty { updated.title = title }
                    if !author.isEmpty { updated.author = author }
                    updated.spineCount = sectionCount
                    updated.spine = (0..<sectionCount).map { "chapter-\($0)" }
                    if !entries.isEmpty { updated.toc = entries }
                    updated.docRenderer = "foliate"
                    updated.docEngineTried = true
                }
            },
            onSectionText: { index, text in
                // The engine's words for a section it rendered — the voice
                // reads exactly the page on screen.
                sectionTexts.set(text, for: index)
            },
            // The pending jump is retried from `handleRelocated` — the webview
            // being READY is not the same as the rendition being up, and
            // `readerGoChapter` needs the book.
            onWebViewReady: { webView = $0; resumeAutoScrollIfNeeded() },
            onChromeTap: {
                Haptics.tap()
                immersiveBarsHidden.toggle()
            },
            onSwipe: { dir in
                Haptics.tap()
                webView?.evaluateJavaScript(dir == "prev" ? "readerPrev()" : "readerNext()", completionHandler: nil)
            },
            onGoChapterFailed: { index, reason in
                // The webview could not carry out the jump (the book was
                // still opening, or the spine index does not exist). The
                // bar was moved optimistically, so it must go BACK to the
                // chapter the reader is actually on — otherwise the bar and
                // the book disagree, and the next press computes a target
                // relative to a chapter the reader never reached.
                Log.shared.info("BookReader: chapter jump to \(index) failed (\(reason))")
                if reason == "book-not-ready" {
                    // The book was still opening: HOLD the jump and run it
                    // as soon as the rendition is up. Dropping it was the
                    // "the chevrons do nothing" report. The bar stays
                    // where it was moved — the jump is still coming.
                    pendingJump = index
                    return
                }
                // The jump cannot happen at all: fall back to the chapter
                // the reader was on before it.
                if let from = pendingJumpFrom {
                    chapterIndex = from
                    chapterFraction = 0
                    lastKnownCFI = nil
                    persistPosition()
                }
                pendingJumpFrom = nil
            },
            // "Read from here": the reader selected a passage in the web
            // surface and picked it from the native selection menu.
            onReadFromHere: { selection in
                Task { @MainActor in
                    await readFromHere(selection)
                }
            }
        )
        .id(reloadToken)
        .overlay {
            if !bookLoaded {
                openingVeil
            }
        }
    }

    private var openingVeil: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("Opening book…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(veilColor)
    }

    private var veilColor: Color {
        switch theme {
        case "dark", "trueBlack": return .black
        case "sepia": return Color(red: 0.96, green: 0.94, blue: 0.89)
        default: return Color(.systemBackground)
        }
    }

    /// The page colour the epub shell paints (reader.js THEMES — the exact
    /// palette, so the bleed behind the tab bar / status bar reads as one
    /// continuous page rather than a near-match). veilColor is deliberately
    /// NOT reused: its dark case is .black while the shell's dark page is
    /// #121212, and the bleed sits directly against the rendered page.
    private var pageColor: Color {
        switch theme {
        case "sepia": return Color(red: 246 / 255, green: 239 / 255, blue: 226 / 255)
        case "dark": return Color(red: 18 / 255, green: 18 / 255, blue: 18 / 255)
        case "trueBlack": return .black
        // E-Ink: the same paper white — the difference lives in the text
        // ink (#000 vs #1a1a1a), which only the shell applies.
        default: return .white
        }
    }

    private var playerBar: some View {
        BookPlayerBar(
            book: book,
            chapterIndex: chapterIndex,
            player: player,
            onToggle: {
                Task {
                    await BookPlaybackController.shared.togglePlay(
                        book: book,
                        chapterIndex: chapterIndex,
                        // Same rule as the landscape rail: a fresh play
                        // starts at the viewed position, a stored bookmark
                        // wins when one exists.
                        from: .fraction(chapterFraction)
                    )
                }
            },
            onExport: {
                Task {
                    await BookPlaybackController.shared.exportChapter(
                        book: book,
                        chapterIndex: chapterIndex
                    )
                }
            },
            // The steppers ride the MINIMISED pill (the chapter bar is gone
            // while minimised) — same semantics as the chapter bar's own
            // chevrons.
            onStepBack: { goChapter(chapterIndex - 1) },
            onStepForward: { goChapter(chapterIndex + 1) },
            stepBackEnabled: chapterIndex > 0,
            stepForwardEnabled: totalChapters == 0 || chapterIndex < totalChapters - 1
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

    // MARK: - Chapter bar

    private var chapterBar: some View {
        HStack(spacing: 16) {
            Button {
                Haptics.tap()
                goChapter(chapterIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(chapterIndex <= 0)

            Spacer()
            Text(chapterLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()

            Button {
                Haptics.tap()
                goChapter(chapterIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(totalChapters > 0 && chapterIndex >= totalChapters - 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var chapterLabel: String {
        if totalChapters > 0 {
            return "Chapter \(chapterIndex + 1) of \(totalChapters) · \(Int((chapterFraction * 100).rounded()))%"
        }
        return "\(Int((chapterFraction * 100).rounded()))%"
    }

    // MARK: - TOC sheet

    private var tocSheet: some View {
        NavigationStack {
            // Keyed by index, not href: real books point several TOC rows at
            // the same spine file (pg1342's first two entries do). Round 6:
            // rows with depth become a DROP-DOWN TREE — entries with children
            // fold their subtree behind a chevron.
            //
            // The tree is the LINUX reader's tree: a row owns every
            // following row that sits deeper than it, until a row at its own
            // level or shallower closes its subtree. A depth JUMP (0
            // straight to 2) still nests — under the nearest shallower row —
            // so no group is ever orphaned and every group is foldable.
            List(visibleTocRows) { row in
                HStack(spacing: 6) {
                    Button {
                        Haptics.tap()
                        showingTOC = false
                        jumpToTocRow(row.entry)
                    } label: {
                        HStack {
                            Text(row.entry.label)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        // The indent is CAPPED at six levels (the Linux
                        // reader's cap): a textbook's contents nests deeper
                        // than that, and past six levels the labels ran off
                        // the screen and the tree became unreadable.
                        .padding(.leading, CGFloat(min(row.entry.depth ?? 0, 6)) * 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if tocHasChildren(row) {
                        Button {
                            Haptics.tap()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                if collapsedTocRows.contains(row.offset) {
                                    collapsedTocRows.remove(row.offset)
                                } else {
                                    collapsedTocRows.insert(row.offset)
                                }
                            }
                        } label: {
                            Image(systemName: collapsedTocRows.contains(row.offset) ? "chevron.right" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(collapsedTocRows.contains(row.offset) ? "Expand section" : "Collapse section")
                    }
                }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingTOC = false }
                }
            }
            .overlay {
                if tocRows.isEmpty {
                    ContentUnavailableView(
                        "No table of contents",
                        systemImage: "list.bullet.rectangle",
                        description: Text("This book doesn't provide one; use the chapter arrows below.")
                    )
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// The rows the sheet shows: the book's own contents, or — when it has
    /// none — a synthesized chapter list.
    ///
    /// The fallback is the Linux reader's rule: a book with no contents is
    /// still navigable by chapter, and a contents sheet that says "nothing
    /// here" while the reader has a chapter bar is a dead end.
    private var tocRows: [BookTocEntry] {
        if !toc.isEmpty { return toc }
        let count = totalChapters > 0 ? totalChapters : (book.spineCount ?? 0)
        guard count > 0 else { return [] }
        return (0..<count).map { index in
            BookTocEntry(
                label: "Chapter \(index + 1)",
                href: "chapter-\(index)",
                spineIndex: index,
                depth: 0
            )
        }
    }

    /// TOC row has children when a following row sits DEEPER than it.
    ///
    /// The old rule wanted a child at exactly `depth + 1`, so a book whose
    /// contents jumps from depth 0 to depth 2 (which is what a textbook's
    /// Volume → Section looks like) showed a group with NO chevron: its
    /// subtree could not be folded, and with thousands of rows the sheet
    /// was a wall. Linux's tree rule — "every following row deeper than
    /// this one, until a row at this level or shallower" — is the one that
    /// survives a depth jump.
    private func tocHasChildren(_ row: TocRow) -> Bool {
        let depth = row.entry.depth ?? 0
        var cursor = row.offset + 1
        while cursor < tocRows.count {
            let d = tocRows[cursor].depth ?? 0
            if d <= depth { return false }
            return true
        }
        return false
    }

    /// The rows minus every subtree under a collapsed row (same stack rule
    /// as the PDF outline tree).
    private var visibleTocRows: [TocRow] {
        var collapsedDepths: [Int] = []
        var out: [TocRow] = []
        for (offset, entry) in tocRows.enumerated() {
            let depth = entry.depth ?? 0
            while let top = collapsedDepths.last, depth <= top {
                collapsedDepths.removeLast()
            }
            if let top = collapsedDepths.last, depth > top {
                continue
            }
            out.append(TocRow(offset: offset, entry: entry))
            if collapsedTocRows.contains(offset) {
                collapsedDepths.append(depth)
            }
        }
        return out
    }

    /// The rows that are FOLDED when the sheet opens: every group that is
    /// not on the path to the chapter the reader is in.
    ///
    /// A textbook's contents is thousands of rows; opening it fully
    /// expanded is the "flat wall of sections" the Linux app fixed. The
    /// groups that CONTAIN the current chapter stay open, so the reader
    /// lands in the right place, and everything else is folded away.
    private func defaultCollapsedTocRows() -> Set<Int> {
        guard !toc.isEmpty else { return [] }
        var open: Set<Int> = []
        if let active = activeTocRowOffset() {
            open.insert(active)
            open.formUnion(activeTocAncestors(of: active))
        }
        var collapsed: Set<Int> = []
        for offset in toc.indices where tocHasChildren(TocRow(offset: offset, entry: toc[offset])) {
            if !open.contains(offset) { collapsed.insert(offset) }
        }
        return collapsed
    }

    /// The row that names the chapter the reader is on: the first row whose
    /// spine index is the current chapter, else the last row before it that
    /// names a chapter at or below it (a group header often carries the
    /// chapter its first child opens).
    private func activeTocRowOffset() -> Int? {
        if let exact = toc.firstIndex(where: { $0.spineIndex == chapterIndex }) {
            return exact
        }
        var candidate: Int? = nil
        for (offset, entry) in toc.enumerated() {
            guard let spine = entry.spineIndex else { continue }
            if spine <= chapterIndex { candidate = offset } else { break }
        }
        return candidate
    }

    /// The ancestors of a row: the nearest preceding row with a smaller
    /// depth, then ITS nearest preceding smaller one, and so on. The chain
    /// is what the Linux app opens when the reader is inside a chapter.
    private func activeTocAncestors(of offset: Int) -> Set<Int> {
        var ancestors: Set<Int> = []
        var depth = toc[offset].depth ?? 0
        var cursor = offset - 1
        while cursor >= 0 && depth > 0 {
            let d = toc[cursor].depth ?? 0
            if d < depth {
                ancestors.insert(cursor)
                depth = d
            }
            cursor -= 1
        }
        return ancestors
    }

    /// A contents row was tapped: move the BOOK there, and — when the book
    /// is speaking — move the VOICE there too.
    ///
    /// The voice part is the Linux reader's rule: without it the reader
    /// jumps with the book still speaking the old chapter (the Nelson
    /// report). The jump carries the row's `#anchor`, so a row that names a
    /// SECTION lands on that section and not on the chapter's first page.
    private func jumpToTocRow(_ entry: BookTocEntry) {
        // Spine index first: the import already resolved it against the
        // book's own spine, and it always lands. `display(href)` silently
        // does nothing when the TOC href and the spine href differ in a
        // directory prefix, percent-encoding or case — which is why "the
        // TOC is there but tapping a chapter does nothing" was true for
        // plenty of books.
        guard let spineIndex = tocJumpTarget(for: entry) else {
            goToHref(entry.href)
            return
        }
        jumpToSpineIndex(spineIndex, fragment: entry.fragment)
        // The voice follows the jump — but only when the book IS speaking.
        // A tap on a row in a silent book must not start reading aloud.
        if player.nowPlayingBookId == book.id.uuidString && player.state != .idle {
            Task {
                await BookPlaybackController.shared.jumpToChapter(
                    book: book,
                    chapterIndex: spineIndex
                )
            }
        }
    }

    // MARK: - Appearance sheet

    private var appearanceSheet: some View {
        NavigationStack {
            Form {
                Section("Theme") {
                    Picker("Theme", selection: $theme) {
                        Text("Light").tag("light")
                        Text("Sepia").tag("sepia")
                        Text("Dark").tag("dark")
                        Text("True Black").tag("trueBlack")
                        Text("E-Ink").tag("eink")
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Picker("Page view", selection: $flow) {
                        Text("Scroll").tag("scrolled")
                        Text("Pages").tag("paginated")
                    }
                    .pickerStyle(.segmented)
                    Toggle("Auto-scroll", isOn: $autoScroll)
                        .disabled(flow != "scrolled")
                    if autoScroll && flow == "scrolled" {
                        LabeledContent("Speed", value: "\(Int(autoScrollSpeed)) px/s")
                        Slider(value: $autoScrollSpeed, in: 10...200, step: 5)
                    }
                } header: {
                    Text("Page")
                } footer: {
                    Text(flow == "scrolled"
                         ? "Auto-scroll turns the pages for you and advances to the next chapter at the bottom."
                         : "Auto-scroll works in Scroll mode.")
                }
                Section {
                    Toggle("Tap page edges to turn", isOn: $tapTurn)
                        .disabled(flow != "paginated")
                    if tapTurn && flow == "paginated" {
                        Toggle("Swap left and right", isOn: $tapInverted)
                    }
                    Toggle("Swipe to turn", isOn: $swipeTurn)
                        .disabled(flow != "paginated")
                } header: {
                    Text("Page turning")
                } footer: {
                    Text(flow == "paginated"
                         ? "Tap the left or right third of the page to turn it; the middle toggles the bars. Scroll mode turns pages by swiping."
                         : "Tap zones and page-turn swipes apply in Pages mode.")
                }
                Section {
                    Picker("Font", selection: $font) {
                        Text("Book").tag("book")
                        Text("Serif").tag("serif")
                        Text("Sans").tag("sans")
                        Text("Mono").tag("mono")
                    }
                    LabeledContent("Text size", value: "\(Int(fontSize))%")
                    Slider(value: $fontSize, in: 70...200, step: 10)
                    LabeledContent("Line height", value: String(format: "%.1f×", lineHeight))
                    Slider(value: $lineHeight, in: 1.2...2.4, step: 0.1)
                    LabeledContent("Paragraph spacing", value: String(format: "%.1f em", paraSpacing))
                    Slider(value: $paraSpacing, in: 0...2, step: 0.1)
                    LabeledContent("Letter spacing", value: String(format: "%.1f pt", letterSpacing))
                    Slider(value: $letterSpacing, in: 0...3, step: 0.5)
                    Toggle("Respect book styling", isOn: $respectStyles)
                } header: {
                    Text("Typography")
                } footer: {
                    Text(respectStyles
                         ? "The publisher's own fonts and spacing are kept; only colors apply."
                         : "Applies to the book pages. The read-along view follows the app's Reading View text size instead.")
                }
                Section {
                    LabeledContent("Page margin", value: "\(margin) px")
                    Slider(
                        value: Binding(
                            get: { Double(margin) },
                            set: { margin = Int($0) }
                        ),
                        in: 0...48,
                        step: 4
                    )
                    .disabled(flow == "paginated")
                } header: {
                    Text("Margins")
                } footer: {
                    Text(flow == "paginated" ? "Margins follow the book in Pages mode." : "")
                }
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingAppearance = false }
                }
            }
            .onAppear { applyAppearance() }
            .onChange(of: theme) { _ in applyAppearance() }
            .onChange(of: fontSize) { _ in applyAppearance() }
            .onChange(of: font) { _ in applyAppearance() }
            .onChange(of: lineHeight) { _ in applyAppearance() }
            .onChange(of: paraSpacing) { _ in applyAppearance() }
            .onChange(of: letterSpacing) { _ in applyAppearance() }
            .onChange(of: margin) { _ in applyAppearance() }
            .onChange(of: respectStyles) { _ in applyAppearance() }
            .onChange(of: flow) { _ in switchFlow() }
            .onChange(of: autoScroll) { _ in pushAutoScroll() }
            .onChange(of: autoScrollSpeed) { _ in pushAutoScrollSpeed() }
            // Page-turn settings ride the full appearance JSON — no reload
            // needed, reader.js reads them live off STATE.
            .onChange(of: tapTurn) { _ in applyAppearance() }
            .onChange(of: swipeTurn) { _ in applyAppearance() }
            .onChange(of: tapInverted) { _ in applyAppearance() }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Actions & plumbing

    /// "Read from here": the reader selected a passage in the web surface
    /// and picked it from the native selection menu.
    ///
    /// The web page and the engine do not read the same bytes — the page
    /// shows the rendered book, the engine reads the chapter's extracted
    /// (and sanitised) text — so the selection's position inside its block
    /// is mapped onto that text by `SelectionOffsetMapper`. The selected
    /// passage alone is the fallback when the block cannot be located.
    @MainActor
    private func readFromHere(_ selection: BookSelection) async {
        guard let text = await BookPlaybackController.shared.chapterText(
            for: book,
            chapterIndex: chapterIndex
        ), !text.isEmpty else {
            Log.shared.info("BookReader: read-from-here — no speech text for chapter \(chapterIndex)")
            return
        }
        let offset = SelectionOffsetMapper.speechOffset(
            blockText: selection.blockText,
            blockOffset: selection.blockOffset,
            speechText: text
        ) ?? SelectionOffsetMapper.speechOffset(
            selectedText: selection.selectedText,
            speechText: text
        )
        guard let offset else {
            Log.shared.info("BookReader: read-from-here — the selection could not be located in the chapter text")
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

    private func handleRelocated(index: Int, fraction: Double, total: Int, cfi: String?) {
        let chapterChanged = index != chapterIndex
        let cfiChanged = cfi != nil && cfi != lastKnownCFI
        let firstRelocation = !bookLoaded
        chapterIndex = max(0, index)
        chapterFraction = fraction
        if let cfi { lastKnownCFI = cfi }
        if total > 0 { totalChapters = total }
        if !bookLoaded { bookLoaded = true }
        // The book is up: a jump that was held because the rendition was
        // not ready can run now.
        if firstRelocation {
            applyPendingJump()
        }
        if chapterChanged || index != persistedChapter {
            // A chapter change is worth a write on its own — it is the
            // unit the resume lands on.
            persistPosition()
        } else if cfiChanged {
            // A mid-chapter move: the CFI is the exact spot, and the old
            // code only persisted on a chapter change, so a book closed
            // WITHOUT leaving the chapter lost the mid-chapter position
            // (the "resume lands at the chapter top" report). Throttled —
            // `relocated` fires on every scroll tick, and a manifest write
            // per tick is a write per frame.
            scheduleCFIPersist()
        }
        // The jump landed — the fallback position is no longer needed.
        if chapterChanged { pendingJumpFrom = nil }
    }

    /// Throttled mid-chapter persistence. Writes at most once every few
    /// seconds while the reader scrolls, so the exact spot survives a
    /// crash or a kill without a manifest write per scroll event.
    ///
    /// The throttle is a WINDOW, not a delay: the timer is NOT restarted by
    /// every relocation. Restarting it on each event means a reader who
    /// keeps scrolling never reaches the write at all — the pending write
    /// was always cancelled before it fired, so the mid-chapter spot was
    /// lost exactly when the reader was moving through the book, which is
    /// when they are most likely to be interrupted.
    @State private var cfiPersistTask: Task<Void, Never>?

    private func scheduleCFIPersist() {
        // A write is ALREADY pending — leave it alone. It fires shortly and
        // writes the LATEST position, so the reader does not need another
        // one.
        //
        // The old code cancelled the pending write and started a new one on
        // EVERY relocation. That is a debounce, and it has a fatal flaw
        // here: `relocated` fires on every scroll tick, so a reader who
        // keeps scrolling never reaches the write at all — the pending
        // write is always cancelled before it fires. The mid-chapter spot
        // was therefore lost exactly when the reader was moving through
        // the book, which is when they are most likely to be interrupted.
        //
        // This is a throttle with a TRAILING write: one write every few
        // seconds while the reader scrolls, and a final one shortly after
        // they stop.
        guard cfiPersistTask == nil else { return }
        cfiPersistTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(cfiPersistInterval * 1_000_000_000))
            guard !Task.isCancelled else { return }
            cfiPersistTask = nil
            persistPosition()
        }
    }

    /// How often the mid-chapter position may be written.
    private let cfiPersistInterval: TimeInterval = 3

    /// Writes the position NOW and drops any pending write.
    ///
    /// Used on the two exits where the pending write cannot be trusted to
    /// fire: the reader being dismissed, and the app being backgrounded.
    private func flushCFIPersist() {
        cfiPersistTask?.cancel()
        cfiPersistTask = nil
        persistPosition()
    }

    private func persistPosition() {
        persistedChapter = chapterIndex
        store.updatePosition(
            book,
            chapterIndex: chapterIndex,
            chapterFraction: chapterFraction,
            cfi: lastKnownCFI
        )
    }

    /// Steps to a chapter.
    ///
    /// The bar moves IMMEDIATELY, not when the webview's relocation event
    /// comes back. It used to wait: `goChapter` only called into JS, so a
    /// command the webview had not picked up yet (the book still opening,
    /// `window.RENDITION` not ready — `readerGoChapter` returns early then)
    /// left the bar on the old chapter. The next press computed the same
    /// target from the same stale index, so the chevrons appeared dead.
    ///
    /// The CFI is cleared with it: a CFI points at a spot INSIDE a
    /// chapter, and keeping chapter 2's CFI while the reader sat on
    /// chapter 1 made a reopen land in the wrong place — the "resume vs
    /// start where I want" discordance on the EPUB side.
    ///
    /// The stepper's no-op guard: pressing "next" while already on the
    /// last chapter must not move. The TOC path uses
    /// `jumpToSpineIndex` instead, which always navigates (a TOC row can
    /// point at a different spot INSIDE the chapter the reader is already
    /// on).
    private func goChapter(_ index: Int) {
        let clamped = clampedSpineIndex(index)
        guard clamped != chapterIndex else { return }
        jumpToSpineIndex(clamped)
    }

    /// Navigates to a spine index, always. Used by the TOC sheet (a row's
    /// `spineIndex`) and by the steppers.
    private func jumpToSpineIndex(_ index: Int, fragment: String? = nil) {
        let clamped = clampedSpineIndex(index)
        pendingJumpFrom = chapterIndex
        chapterIndex = clamped
        chapterFraction = 0
        // A CFI from another chapter is meaningless here — it would send
        // the reopen to a spot in a chapter the reader has left.
        lastKnownCFI = nil
        persistPosition()
        // The anchor rides along when the row named a SECTION: the engine
        // opens the chapter and scrolls to it, so the contents row lands
        // where the book says it does (the Linux reader's rule).
        let anchor = fragment.map { f -> String in
            let encoded = (try? String(data: JSONEncoder().encode(f), encoding: .utf8)) ?? "\"\""
            return ", \(encoded)"
        } ?? ""
        webView?.evaluateJavaScript("readerGoChapter(\(clamped)\(anchor))", completionHandler: nil)
    }

    /// The spine index a TOC row jumps to. Manifest rows carry one; rows
    /// from the webview fallback toc (and old manifests) resolve by matching
    /// the href against the spine's zip paths — path-component exact, so
    /// "1.xhtml" can never match "11.xhtml". nil = unresolvable; the caller
    /// falls back to display(href), the pre-spineIndex behavior.
    private func tocJumpTarget(for entry: BookTocEntry) -> Int? {
        if let spineIndex = entry.spineIndex { return spineIndex }
        guard let spine = book.spine else { return nil }
        let href = entry.href
        return spine.firstIndex { $0 == href || $0.hasSuffix("/" + href) }
    }

    /// Runs a jump that was held because the book was still opening.
    private func applyPendingJump() {
        guard let pendingJump else { return }
        self.pendingJump = nil
        webView?.evaluateJavaScript("readerGoChapter(\(pendingJump))", completionHandler: nil)
    }

    /// The spine index, clamped into the book's range. An unknown chapter
    /// count (the book has not reported its total yet) leaves the upper
    /// bound open — the webview ignores an out-of-range index anyway, and
    /// clamping to 0 would make the first press a no-op.
    private func clampedSpineIndex(_ index: Int) -> Int {
        let lower = max(0, index)
        guard totalChapters > 0 else { return lower }
        return max(0, min(totalChapters - 1, lower))
    }

    private func goToHref(_ href: String) {
        // JSON-encode the href: it comes from book content, never trust it
        // as a raw JS literal.
        guard let encoded = try? String(
            data: JSONEncoder().encode(href),
            encoding: .utf8
        ) else { return }
        webView?.evaluateJavaScript("readerGoToHref(\(encoded))", completionHandler: nil)
    }

    private func applyAppearance() {
        applyAppearanceDebounced()
    }

    /// Slider drags fire onChange per step — each one used to push an
    /// evaluateJavaScript call straight into the webview. 150 ms after the
    /// drag settles is visually indistinguishable and keeps the bridge
    /// quiet. The full appearance state goes over as one JSON command so
    /// every setting shares one code path.
    @State private var appearanceTask: Task<Void, Never>?

    private func applyAppearanceDebounced() {
        appearanceTask?.cancel()
        appearanceTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            webView?.evaluateJavaScript(ReaderAppearance.load().jsCommand, completionHandler: nil)
        }
    }

    /// epub.js flow is fixed at rendition creation — the switch rebuilds the
    /// shell webview with the new query param. The veil covers the rebuild;
    /// the fresh shell restores position from lastKnownCFI.
    private func switchFlow() {
        Haptics.tap()
        withAnimation(.easeInOut(duration: 0.2)) {
            bookLoaded = false
            reloadToken += 1
        }
    }

    /// A fresh webview (first open or flow-switch reload) resumes auto-scroll
    /// when the persisted toggle says so — the JS loop never survives the
    /// reload itself.
    private func resumeAutoScrollIfNeeded() {
        let appearance = ReaderAppearance.load()
        guard appearance.autoScroll, !appearance.flowIsPaginated else { return }
        webView?.evaluateJavaScript(
            "readerAutoScroll(true, \(appearance.autoScrollSpeed))",
            completionHandler: nil
        )
    }

    private func pushAutoScroll() {
        let appearance = ReaderAppearance.load()
        webView?.evaluateJavaScript(
            "readerAutoScroll(\(appearance.autoScroll), \(appearance.autoScrollSpeed))",
            completionHandler: nil
        )
    }

    private func pushAutoScrollSpeed() {
        webView?.evaluateJavaScript(
            "readerAutoScrollSpeed(\(autoScrollSpeed))",
            completionHandler: nil
        )
    }
}
