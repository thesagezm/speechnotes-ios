import SwiftUI
import WebKit
import SpeechLogic
import SlideDeckKit

/// The slide-deck reader: the deck is shown AS THE DECK — every slide laid
/// out as PowerPoint laid it out, never flattened to extracted text and
/// never converted to EPUB. The resolved deck (SlideDeckKit) is rendered as
/// one HTML document in a WKWebView — the Linux reader's exact pipeline
/// (`sn-ui/src/slideview/document.rs` + `script.rs`), retargeted to iOS:
/// media rides the `deck://media/<index>` scheme handler, the injected
/// script reports `slidechanged:<n>` through the `snslides` message handler,
/// and one slide is one speech chapter.
struct BookSlidesView: View {
    let book: Book
    let store: BooksStore
    @EnvironmentObject private var player: SpeechPlayer
    @EnvironmentObject private var appTheme: AppTheme
    @Environment(\.scenePhase) private var scenePhase
    /// Visual reading time — the same fold pattern as the other readers.
    @State private var readingRecorder = StatsRecorder(kind: .reading)

    @State private var slideIndex: Int
    @State private var slideCount: Int
    @State private var showingTOC = false
    @State private var errorMessage: String?
    /// The rendered deck document (nil until the parse lands — the parse is
    /// the expensive part and runs off main, like every book open).
    @State private var deckHTML: String?
    /// The parsed deck's media, served to the webview through the scheme
    /// handler (kept alive beside the HTML that references it).
    @State private var deckMedia: [DeckMedia] = []
    @State private var webView: WKWebView?
    /// True once the deck document finished loading — a slide jump issued
    /// before it is held and retried (the epub reader's pendingJump rule).
    @State private var webViewReady = false
    /// The slide whose position was last written to the manifest — the
    /// script's scroll reporting fires on every settled scroll, and only a
    /// slide CHANGE persists.
    @State private var persistedSlide: Int
    /// A slide jump requested before the deck finished parsing.
    @State private var pendingSlide: Int?
    @AppStorage("readAlongEnabled") private var readAlongEnabled = true
    /// While THIS book speaks (and read-along is on) the webview surface
    /// swaps to the native ReadAlongView — the epub reader's exact pattern.
    private var showsReadAlong: Bool {
        readAlongEnabled
            && player.readAlongActive
            && player.nowPlayingBookId == book.id.uuidString
    }

    init(book: Book, store: BooksStore) {
        self.book = book
        self.store = store
        let saved = book.position
        _slideIndex = State(initialValue: saved?.chapterIndex ?? 0)
        _persistedSlide = State(initialValue: saved?.chapterIndex ?? -1)
        _slideCount = State(initialValue: book.spineCount ?? 0)
    }

    private var chapterIsActive: Bool {
        player.nowPlayingBookId == book.id.uuidString
    }

    /// The book's CURRENT manifest entry (the backfill can refresh the TOC
    /// after the reader was handed its snapshot — the PDF reader's liveBook
    /// pattern).
    private var liveBook: Book {
        store.books.first(where: { $0.id == book.id })
            ?? store.deletedBooks.first(where: { $0.id == book.id })
            ?? book
    }

    private var toc: [BookTocEntry] {
        liveBook.toc ?? book.toc ?? []
    }

    /// Tap-to-hide chrome — PER-SURFACE storage (round 5).
    @AppStorage("immersiveBars.deck") private var immersiveBarsHidden = false
    /// Portrait bottom controls collapsed to the Notes-style pill (shared
    /// with the other book readers).
    @AppStorage("bookBarMinimized") private var bookBarMinimized = false

    /// Reader surface + playback controls, arranged per orientation — the
    /// same guided-rotation shape as the EPUB/PDF readers: one
    /// GeometryReader, one content identity, an explicit transition.
    @ViewBuilder
    private var readerLayout: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            ZStack(alignment: .bottom) {
                if landscape {
                    HStack(spacing: 0) {
                        readerSurface
                            .layoutPriority(-1)
                        railPlayerBar
                            .layoutPriority(1)
                    }
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    readerSurface
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            VStack(spacing: 0) {
                                if !bookBarMinimized {
                                    slideBar
                                }
                                playerBar
                            }
                        }
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: landscape)
        }
    }

    /// Trailing rail for landscape — the book twin of the note editor's rail.
    private var railPlayerBar: some View {
        PlaybackRail(
            action: PlaybackRail.Action(
                onChangeVoice: nil,
                onTogglePlay: {
                    Task {
                        await BookPlaybackController.shared.togglePlay(
                            book: book,
                            chapterIndex: slideIndex
                        )
                    }
                },
                onStop: { player.stop() },
                onToggleReadAlong: { readAlongEnabled.toggle() },
                readAlongOn: readAlongEnabled,
                rate: player.rateMultiplier,
                onRateChange: { player.rateMultiplier = $0 },
                onStepBack: { goSlide(slideIndex - 1) },
                onStepForward: { goSlide(slideIndex + 1) },
                stepLabel: slideCount > 0 ? "Slide \(slideIndex + 1)/\(slideCount)" : nil,
                stepBackEnabled: slideIndex > 0,
                stepForwardEnabled: slideCount == 0 || slideIndex < slideCount - 1
            ),
            voiceLabel: player.currentVoiceDescription,
            progress: player.progress,
            isGenerating: chapterIsActive && player.state == .generating,
            isPlayEnabled: true,
            sessionActive: chapterIsActive
                && (player.state == .speaking || player.state == .paused || player.state == .generating),
            isSpeaking: chapterIsActive && player.state == .speaking
        )
    }

    var body: some View {
        readerLayout
            .navigationTitle(book.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(immersiveBarsHidden ? .hidden : .visible, for: .navigationBar)
            .immersiveTabBar(immersiveBarsHidden)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.tap()
                        showingTOC = true
                    } label: {
                        Label("Slides", systemImage: "sidebar.leading")
                    }
                }
            }
            .sheet(isPresented: $showingTOC) {
                tocSheet
            }
            .sheet(isPresented: exportShareBinding) {
                if let url = player.shareURL {
                    ShareSheet(items: [url])
                }
            }
            .alert(
                "Couldn't open deck",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "Unknown error.")
            }
            .keepScreenAwake(.pdfReader)
            .onAppear {
                store.markOpened(book)
                readingRecorder.begin(subjectId: book.id.uuidString)
                player.miniPlayerSuppressed = player.nowPlayingBookId == book.id.uuidString
            }
            .onChange(of: player.nowPlayingBookId) { _ in
                player.miniPlayerSuppressed = player.nowPlayingBookId == book.id.uuidString
            }
            .onChange(of: scenePhase) { phase in
                switch phase {
                case .active:
                    readingRecorder.begin(subjectId: book.id.uuidString)
                case .background:
                    readingRecorder.end()
                default:
                    readingRecorder.end()
                }
            }
            .onDisappear {
                player.miniPlayerSuppressed = false
                readingRecorder.end()
            }
            .task {
                await loadDeck()
            }
    }

    // MARK: - Deck load

    /// Parses the deck OFF the main actor and renders the whole-deck HTML
    /// once. A deck that cannot be parsed says so — it never falls back to
    /// an EPUB flattening, which is the thing this reader exists to prevent.
    private func loadDeck() async {
        guard deckHTML == nil else { return }
        let archiveURL = BooksStore.originalFileURL(book)
        let ext = book.format.fileExtension
        let rendered: (html: String, media: [DeckMedia])? = await Task.detached(priority: .userInitiated) { () -> (String, [DeckMedia])? in
            guard let data = try? Data(contentsOf: archiveURL, options: .mappedIfSafe) else { return nil }
            do {
                let deck = try DeckParser.parse(data)
                return (DeckHTML.deckHTML(deck), deck.media)
            } catch SlideError.encrypted {
                return nil
            } catch {
                Log.shared.error("BookSlides: \(ext) deck of \(book.title) failed to render: \(error)")
                return nil
            }
        }.value
        guard let rendered else {
            errorMessage = book.importError ?? "This \(ext.uppercased()) could not be opened as a slide deck."
            return
        }
        deckHTML = rendered.html
        deckMedia = rendered.media
        slideCount = max(slideCount, book.spineCount ?? 0)
    }

    // MARK: - Reader surface (read-along swap + deck webview + veil)

    private var readerSurface: some View {
        Group {
            if showsReadAlong {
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
                                chapterIndex: slideIndex
                            )
                        )
                    }
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    Haptics.tap()
                    immersiveBarsHidden.toggle()
                }
            } else if let html = deckHTML {
                DeckWebView(
                    html: html,
                    media: deckMedia,
                    startSlide: slideIndex,
                    onSlideChanged: handleSlideChanged,
                    onReady: { webView = $0; applyPendingSlide() },
                    onChromeTap: {
                        Haptics.tap()
                        immersiveBarsHidden.toggle()
                    },
                    onReadFromHere: { selection in
                        Task { @MainActor in
                            await readFromHere(selection)
                        }
                    }
                )
            } else if errorMessage == nil {
                openingVeil
            }
        }
    }

    private var openingVeil: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("Opening deck…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    /// The deck scrolled (or stepped) to another slide: the position records
    /// like a chapter's, debounced to actual CHANGES (the script reports on
    /// every settled scroll).
    private func handleSlideChanged(_ index: Int) {
        guard index >= 0 else { return }
        slideIndex = index
        if index != persistedSlide {
            persistedSlide = index
            store.updatePosition(book, chapterIndex: index, chapterFraction: 0)
        }
    }

    private func applyPendingSlide() {
        webViewReady = true
        if let pending = pendingSlide {
            pendingSlide = nil
            goSlide(pending)
        } else if slideIndex > 0 {
            goSlide(slideIndex)
        }
    }

    private func goSlide(_ index: Int) {
        guard index >= 0, slideCount == 0 || index < slideCount else { return }
        guard webViewReady, let webView else {
            // The webview is still loading the document: hold the jump and
            // run it when the deck lands (the epub reader's pendingJump).
            pendingSlide = index
            slideIndex = index
            return
        }
        slideIndex = index
        webView.evaluateJavaScript("__snslides.show(\(index))", completionHandler: nil)
    }

    // MARK: - Read from here

    /// "Read from here" on a slide: start the voice at the selected
    /// passage.
    ///
    /// The selection names the SLIDE it sits on — one slide is one speech
    /// chapter — so the chapter's text is what the engine reads, and the
    /// selection's offset is mapped onto it with the same mapper the book
    /// reader uses. A selection can sit on a slide that is not the one
    /// nearest the viewport's centre (a half-visible neighbour is
    /// selectable too), so the slide the SELECTION names is the one that is
    /// read, not the one that happens to be on screen.
    @MainActor
    private func readFromHere(_ selection: SlideSelection) async {
        let slide = selection.slideIndex ?? slideIndex
        guard let text = await BookPlaybackController.shared.chapterText(for: book, chapterIndex: slide),
              !text.isEmpty else {
            Log.shared.error("BookSlides: no chapter text for slide \(slide) of \(book.title)")
            return
        }
        let offset = SelectionOffsetMapper.speechOffset(
            blockText: selection.blockText,
            blockOffset: selection.blockOffset,
            speechText: text
        ) ?? SelectionOffsetMapper.speechOffset(selectedText: selection.selectedText, speechText: text)
        guard let offset else {
            Log.shared.error("BookSlides: selection not found in slide \(slide) of \(book.title)")
            return
        }
        Haptics.tap()
        // Keep the deck on the slide that is being read: the chapter chain
        // advances by slide, and the reader should be looking at the slide
        // the voice is on.
        if slide != slideIndex { goSlide(slide) }
        player.playFrom(
            text,
            at: offset,
            book: SpeechPlayer.BookPlaybackRef(
                id: book.id.uuidString,
                title: book.title,
                chapterIndex: slide
            )
        )
    }

    // MARK: - Bars and sheets

    private var slideBar: some View {
        HStack(spacing: 16) {
            Button {
                Haptics.tap()
                goSlide(slideIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(slideIndex <= 0)

            Spacer()
            Text(slideLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()

            Button {
                Haptics.tap()
                goSlide(slideIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(slideCount > 0 && slideIndex >= slideCount - 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var slideLabel: String {
        slideCount > 0 ? "Slide \(slideIndex + 1) of \(slideCount)" : "Slide \(slideIndex + 1)"
    }

    private var playerBar: some View {
        BookPlayerBar(
            book: book,
            chapterIndex: slideIndex,
            player: player,
            onToggle: {
                Task {
                    await BookPlaybackController.shared.togglePlay(
                        book: book,
                        chapterIndex: slideIndex
                    )
                }
            },
            onExport: {
                Task {
                    await BookPlaybackController.shared.exportChapter(
                        book: book,
                        chapterIndex: slideIndex
                    )
                }
            },
            onStepBack: { goSlide(slideIndex - 1) },
            onStepForward: { goSlide(slideIndex + 1) },
            stepBackEnabled: slideIndex > 0,
            stepForwardEnabled: slideCount == 0 || slideIndex < slideCount - 1
        )
    }

    private var tocSheet: some View {
        NavigationStack {
            List(Array(toc.enumerated()), id: \.offset) { row in
                Button {
                    Haptics.tap()
                    showingTOC = false
                    goSlide(row.element.spineIndex ?? row.offset)
                } label: {
                    HStack {
                        Text(row.element.label)
                            .lineLimit(2)
                            .foregroundStyle(.primary)
                        Spacer()
                        if row.offset == slideIndex {
                            Image(systemName: "speaker.wave.2")
                                .foregroundStyle(.tint)
                        }
                    }
                }
            }
            .navigationTitle("Slides")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingTOC = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var exportShareBinding: Binding<Bool> {
        Binding(
            get: { player.shareURL != nil },
            set: { if !$0 { player.shareURL = nil } }
        )
    }
}

// MARK: - Deck webview

/// A passage the reader selected on a slide.
///
/// The deck knows WHAT was selected and WHICH slide it sits on; the native
/// side knows what the ENGINE will say (that slide's chapter text). The two
/// are joined by `SelectionOffsetMapper`, exactly as in the book reader.
private struct SlideSelection: Sendable {
    /// The selected passage — what "Copy" puts on the pasteboard and the
    /// fallback search when the block cannot be located in the chapter text.
    let selectedText: String
    /// The text of the block the selection sits in (the paragraph or table
    /// cell the deck put it in).
    let blockText: String
    /// The selection's start, as a UTF-16 offset into `blockText`.
    let blockOffset: Int
    /// The slide the selection sits on — the chapter it maps onto.
    let slideIndex: Int?
}

/// What the deck's page reports about a selection, unpacked out of the
/// script message before it travels to the main actor: the message's own
/// dictionary is not Sendable, and the hop that presents the menu must not
/// carry one.
private struct DeckSelectionPayload: Sendable {
    let selectedText: String
    let blockText: String
    let blockOffset: Int
    /// The slide the selection sits on — nil when the page could not place
    /// it (the reader then uses the slide it is showing).
    let slideIndex: Int?
    let rectX: Double?
    let rectY: Double?
    let rectWidth: Double?
    let rectHeight: Double?
}

/// One WKWebView carrying the whole-deck document. Media rides the
/// `deck://media/<index>` scheme handler; the injected script reports
/// `slidechanged:<n>` (scroll) and `chromeTap` (tap-to-hide-chrome) through
/// the `snslides` message handler, and the selection script reports a
/// selected passage through `snsel` so the native menu can offer
/// "Read from here" on a slide too.
private struct DeckWebView: UIViewRepresentable {
    let html: String
    let media: [DeckMedia]
    let startSlide: Int
    let onSlideChanged: (Int) -> Void
    let onReady: (WKWebView) -> Void
    let onChromeTap: () -> Void
    /// The reader selected a passage on a slide and picked "Read from here"
    /// from the native menu.
    var onReadFromHere: ((SlideSelection) -> Void)? = nil

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "snslides")
        config.userContentController.add(context.coordinator, name: "snsel")
        // The selection script: a long press on a slide's text raises the
        // SAME native menu the book reader raises (the deck is one document
        // in one frame, so no frame plumbing is needed).
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.selectionScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
        config.setURLSchemeHandler(DeckMediaSchemeHandler(media: media), forURLScheme: DeckHTML.mediaScheme)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.navigationDelegate = context.coordinator
        // The native selection menu. `UIEditMenuInteraction` (iOS 16+) can
        // present a menu ON DEMAND: the page reports a selection and the
        // menu is raised over it — the book reader's exact pattern. The
        // interaction lives on an ANCHOR — a clear view that does not
        // intercept touches — so the deck's own gestures survive and the
        // menu only ever appears because WE present it.
        let anchor = UIView(frame: webView.bounds)
        anchor.isUserInteractionEnabled = false
        anchor.backgroundColor = .clear
        let selectionMenu = UIEditMenuInteraction(delegate: context.coordinator)
        anchor.addInteraction(selectionMenu)
        webView.addSubview(anchor)
        anchor.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            anchor.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            anchor.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            anchor.topAnchor.constraint(equalTo: webView.topAnchor),
            anchor.bottomAnchor.constraint(equalTo: webView.bottomAnchor)
        ])
        context.coordinator.selectionMenu = selectionMenu
        context.coordinator.webView = webView
        webView.loadHTMLString(html, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.callbacks = self
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(callbacks: self)
    }

    /// The deck's selection script: a long press on a slide's text raises
    /// the SAME native menu the book reader raises — "Read from here" and
    /// "Copy", over the selected passage.
    ///
    /// The deck is ONE document in ONE frame, so there is no frame relay
    /// and no zoom to undo: the page's own `__snslides.selectionInfo()`
    /// already knows which slide the selection sits on, which block (a
    /// paragraph or a table cell — the deck's read units) it is in and
    /// where in that block it starts. The script's own job is to find the
    /// SELECTION — by contextmenu, by a press held still, and by the
    /// selection itself appearing — and to hand it over.
    ///
    /// The timings are the book reader's, unchanged: a long press is a long
    /// press, and the settle window is what covers a device on which the
    /// selection lands late.
    static let selectionScript: String = #"""
    (function () {
      if (window.__snDeckSelection) { return; }
      window.__snDeckSelection = true;

      var CHANNEL = 'snsel';

      // The press detector's timings.
      var PRESS_MS = 450;
      var PRESS_SLOP_PX = 12;
      // The window in which a selection that is still FORMING is looked
      // for. The selection can land after the press began (a slow device),
      // and a report that misses it leaves the reader with WebKit's own
      // callout — which has no "Read from here" in it.
      var PRESS_SETTLE_STEPS = [0, 60, 150, 300, 500, 800, 1200, 1700];
      var PRESS_SETTLE_WINDOW_MS = 4710;
      var PRESS_IGNORED_TAGS = {
        A: 1, IMG: 1, SVG: 1, VIDEO: 1, AUDIO: 1, INPUT: 1, TEXTAREA: 1, BUTTON: 1
      };
      // Two triggers can see one selection (the contextmenu event and the
      // press detector): it is reported once.
      var DUPLICATE_WINDOW_MS = 400;

      function postToNative(payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[CHANNEL]) {
            window.webkit.messageHandlers[CHANNEL].postMessage(payload);
          }
        } catch (e) {}
      }

      function elementOf(node) {
        var n = node;
        while (n && n.nodeType === 3) { n = n.parentNode; }
        return n && n.nodeType === 1 ? n : null;
      }

      function insideLink(node) {
        var n = elementOf(node);
        while (n) {
          if (n.tagName && n.tagName.toLowerCase() === 'a') { return true; }
          n = n.parentNode;
        }
        return false;
      }

      function liveSelection() {
        var sel = window.getSelection ? window.getSelection() : null;
        if (!sel || sel.isCollapsed || sel.rangeCount === 0) { return null; }
        var text = String(sel);
        if (!text || !text.trim()) { return null; }
        return sel;
      }

      // The deck's own resolver: which slide, which block, where in it.
      // The deck script owns the block rules — a paragraph or a table cell
      // are the deck's read units, and its block text is the bullet-FREE
      // text the engine actually speaks — so the selection is described by
      // the same code that renders it.
      function deckInfo() {
        var api = window.__snslides;
        if (!api || typeof api.selectionInfo !== 'function') { return null; }
        try { return api.selectionInfo(); } catch (e) { return null; }
      }

      var lastReportedKey = '';
      var lastReportedAt = 0;

      // Whether a point sits inside the selection — with a margin, so a
      // finger on the last line of a paragraph still counts as "on it".
      function pointInRect(px, py, rect, margin) {
        return px >= rect.left - margin && px <= rect.right + margin
            && py >= rect.top - margin && py <= rect.bottom + margin;
      }

      // Reports the live selection to the native menu. `skipKey` names the
      // selection that already existed when the press began; `point` is
      // where the finger went down, and it makes the SAME selection
      // reportable again — a second long press on a passage that is
      // already selected is a deliberate request, and skipping it is what
      // made the menu show up only the FIRST time on a passage.
      function reportSelection(skipKey, point) {
        var sel = liveSelection();
        if (!sel) { return false; }
        var range = sel.getRangeAt(0);
        if (insideLink(range.startContainer)) { return false; }
        var text = String(sel);
        var rect = range.getBoundingClientRect();
        var key = text + '|' + Math.round(rect.left) + ',' + Math.round(rect.top);
        if (skipKey && key === skipKey) {
          var onIt = point && pointInRect(point.x, point.y, rect, 24);
          if (!onIt) { return false; }
        }
        var now = Date.now();
        if (key === lastReportedKey && now - lastReportedAt < DUPLICATE_WINDOW_MS) { return true; }
        lastReportedKey = key;
        lastReportedAt = now;

        // The deck's own answer. It can be missing when the selection sits
        // outside a paragraph or a table cell; the passage alone is still
        // worth a menu (Copy wants it, and the native side can fall back
        // to searching the passage in the chapter text).
        var info = deckInfo();
        var slide = -1;
        var blockText = '';
        var blockOffset = 0;
        if (info) {
          if (typeof info.slide === 'number' && info.slide >= 0) { slide = info.slide; }
          blockText = info.blockText || '';
          if (typeof info.blockOffset === 'number') { blockOffset = info.blockOffset; }
        }
        postToNative({
          selectedText: text,
          blockText: blockText,
          blockOffset: blockOffset,
          slideIndex: slide,
          rect: { x: rect.left, y: rect.top, w: rect.width, h: rect.height }
        });
        return true;
      }

      // A name for the current selection — its text and where it sits — so
      // the press detector can tell the selection that was already there
      // from the one the press makes.
      function selectionKey() {
        var sel = liveSelection();
        if (!sel) { return ''; }
        var rect = sel.getRangeAt(0).getBoundingClientRect();
        return String(sel) + '|' + Math.round(rect.left) + ',' + Math.round(rect.top);
      }

      // Looks again for a selection over the next few ticks. Two cases need
      // it: a contextmenu event that arrives BEFORE the long press has made
      // its selection, and the press detector, which fires before the
      // system's own long press does.
      var watchTimer = null;

      function watchForSelection(skipKey, point) {
        if (watchTimer) { clearTimeout(watchTimer); }
        var steps = PRESS_SETTLE_STEPS.slice();
        var spent = 0;
        (function step() {
          if (!steps.length) { watchTimer = null; return; }
          var delay = steps.shift();
          spent += delay;
          watchTimer = setTimeout(function () {
            watchTimer = null;
            if (reportSelection(skipKey, point)) { return; }
            if (spent >= PRESS_SETTLE_WINDOW_MS) { watchTimer = null; return; }
            step();
          }, delay);
        })();
      }

      // --- trigger 1: the contextmenu event ----------------------------------
      // WebKit dispatches it for a long press, and preventDefault() is what
      // keeps its own callout off the screen — so the native menu is the
      // only one, which is why that menu carries Copy.
      document.addEventListener('contextmenu', function (event) {
        if (insideLink(event.target)) { return; }
        if (reportSelection('', null)) {
          event.preventDefault();
          return;
        }
        // No selection yet — it may be a beat behind the event.
        watchForSelection('', null);
      }, true);

      // --- trigger 2: the press itself ----------------------------------------
      // Whether iOS WebKit dispatches contextmenu for a TEXT long press is
      // not something to bet on, so the press is watched directly: a touch
      // held still for PRESS_MS starts the same look-again loop, and a
      // selection that appears inside it is reported exactly as trigger 1
      // would have. When both triggers see the selection the duplicate
      // window keeps it to one report.
      //
      // Passive listeners only: nothing here can hold a touch up, so the
      // deck's own swipe navigation is untouched.
      var press = null;

      function endPress() {
        if (press && press.timer) { clearTimeout(press.timer); }
        press = null;
      }

      document.addEventListener('touchstart', function (event) {
        var down = event.touches ? event.touches.length : 1;
        endPress();
        // Two fingers are a pinch, never a press on a word.
        if (down > 1) { return; }
        var t = event.changedTouches && event.changedTouches[0];
        var target = elementOf(event.target);
        if (!t || !target || insideLink(target)
            || PRESS_IGNORED_TAGS[target.tagName.toUpperCase()]) { return; }
        var p = { x: t.clientX, y: t.clientY, moved: false, timer: null, skipKey: selectionKey() };
        press = p;
        p.timer = setTimeout(function () {
          p.timer = null;
          if (press !== p || p.moved) { return; }
          watchForSelection(p.skipKey, { x: p.x, y: p.y });
        }, PRESS_MS);
      }, { passive: true });

      // --- trigger 3: the selection itself -------------------------------------
      // A selection that appears WHILE a press is being held is reported the
      // moment it exists, instead of on the next tick of the watch — which
      // is what makes the menu appear the same way on a fast phone and on a
      // slow one, where the selection can take a while to settle.
      //
      // A MOVED press is not a press: dragging the handles (or a drag
      // select) must not raise the menu on every selection change.
      document.addEventListener('selectionchange', function () {
        var p = press;
        if (!p || p.moved) { return; }
        reportSelection(p.skipKey, { x: p.x, y: p.y });
      });

      document.addEventListener('touchmove', function (event) {
        var p = press;
        if (!p || p.moved) { return; }
        var t = event.changedTouches && event.changedTouches[0];
        if (!t) { return; }
        if (Math.abs(t.clientX - p.x) > PRESS_SLOP_PX
            || Math.abs(t.clientY - p.y) > PRESS_SLOP_PX) {
          p.moved = true;
          if (p.timer) { clearTimeout(p.timer); p.timer = null; }
        }
      }, { passive: true });

      document.addEventListener('touchend', function (event) {
        // Every finger is up. A press that ended before PRESS_MS was a tap
        // or a swipe; one that lasted past it has already started its watch.
        if (!event.touches || event.touches.length === 0) { endPress(); }
      }, { passive: true });

      // touchcancel is deliberately NOT the end of a press: WebKit sends it
      // when the system takes a touch over — at the long press itself. A
      // cancelled scroll has already moved, and a cancelled pinch already
      // has a second finger.
    })();
    """#

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIEditMenuInteractionDelegate {
        var callbacks: DeckWebView
        private var reportedReady = false
        /// The native selection menu's interaction. Weak — the anchor owns
        /// it (UIKit retains the interactions attached to a view).
        weak var selectionMenu: UIEditMenuInteraction?
        /// The webview this coordinator drives — the menu is anchored in it.
        weak var webView: WKWebView?
        /// The passage the last selection reported — what the native menu
        /// offers ("Read from here" / "Copy").
        private var pendingSelection: SlideSelection?
        /// The slide the pending selection sits on — the chapter it maps
        /// onto. Resolved from the page (the selection can sit on a slide
        /// that is not the one nearest the viewport's centre).
        private var pendingSlideIndex: Int?
        /// The slide the deck last reported — the fallback when the page
        /// cannot place the selection.
        private var currentSlide = 0
        /// Where that selection sits, in the interaction's view — the menu's
        /// arrow points at this rect.
        private var menuTargetRect: CGRect = .null

        init(callbacks: DeckWebView) {
            self.callbacks = callbacks
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "snsel" {
                handleSelectionMessage(message)
                return
            }
            guard message.name == "snslides", let body = message.body as? String else { return }
            // The delegate callback is not MainActor — bridge into one, like
            // BookWebView's coordinator does, so the view-state closures run
            // on the main actor.
            Task { @MainActor [weak self] in
                self?.handleMessage(body)
            }
        }

        /// The reader selected a passage on a slide: raise the native menu
        /// at the selection ("Read from here" + "Copy").
        ///
        /// The message is unpacked HERE, on the callback's own thread, into
        /// a Sendable payload: the `WKScriptMessage` itself is not
        /// Sendable, and it must not travel into the main-actor hop that
        /// presents the menu.
        private func handleSelectionMessage(_ message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let selectedText = body["selectedText"] as? String ?? ""
            guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let rect = body["rect"] as? [String: Any]
            // The page reports the slide it could not place as -1: that is
            // "unknown", not "the slide before the first one".
            let reportedSlide = (body["slideIndex"] as? NSNumber)?.intValue
            let slideIndex = (reportedSlide != nil && reportedSlide! >= 0) ? reportedSlide : nil
            let payload = DeckSelectionPayload(
                selectedText: selectedText,
                blockText: body["blockText"] as? String ?? "",
                blockOffset: (body["blockOffset"] as? NSNumber)?.intValue ?? 0,
                slideIndex: slideIndex,
                rectX: (rect?["x"] as? NSNumber)?.doubleValue,
                rectY: (rect?["y"] as? NSNumber)?.doubleValue,
                rectWidth: (rect?["w"] as? NSNumber)?.doubleValue,
                rectHeight: (rect?["h"] as? NSNumber)?.doubleValue
            )
            Task { @MainActor [weak self] in
                self?.presentSelection(payload)
            }
        }

        @MainActor private func presentSelection(_ payload: DeckSelectionPayload) {
            pendingSelection = SlideSelection(
                selectedText: payload.selectedText,
                blockText: payload.blockText,
                blockOffset: payload.blockOffset,
                slideIndex: payload.slideIndex
            )
            pendingSlideIndex = payload.slideIndex
            let rect: CGRect
            if let rectX = payload.rectX, let rectY = payload.rectY {
                rect = CGRect(
                    x: rectX,
                    y: rectY,
                    width: payload.rectWidth ?? 1,
                    height: payload.rectHeight ?? 1
                )
            } else {
                rect = .null
            }
            presentSelectionMenu(at: rect)
        }

        /// Presents the native menu over the selection.
        ///
        /// The page reports a rect in the viewport's CSS pixels; the
        /// webview's scroll view holds CONTENT coordinates in points, so the
        /// rect is moved by the scroll offset and the safe-area inset and
        /// converted into the webview's own space (the anchor the
        /// interaction lives on covers the webview).
        @MainActor private func presentSelectionMenu(at rect: CGRect) {
            guard let webView else { return }
            let scrollView = webView.scrollView
            let inset = scrollView.adjustedContentInset
            let zoom = scrollView.zoomScale
            let targetRect: CGRect
            if rect.isNull || rect.isEmpty {
                // No usable rect: the menu points at the middle of the page
                // rather than not going up at all.
                let bounds = webView.bounds
                targetRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
            } else {
                let scaled = CGRect(
                    x: rect.minX * zoom,
                    y: rect.minY * zoom,
                    width: rect.width * zoom,
                    height: rect.height * zoom
                )
                let contentPoint = CGPoint(
                    x: scaled.minX + scrollView.contentOffset.x + inset.left,
                    y: scaled.minY + scrollView.contentOffset.y + inset.top
                )
                let origin = scrollView.convert(contentPoint, to: webView)
                targetRect = CGRect(origin: origin, size: scaled.size)
            }
            menuTargetRect = targetRect
            let configuration = UIEditMenuConfiguration(
                identifier: nil,
                sourcePoint: CGPoint(x: targetRect.midX, y: targetRect.midY)
            )
            selectionMenu?.presentEditMenu(with: configuration)
        }

        // MARK: UIEditMenuInteractionDelegate (the native selection menu)

        /// The menu at the selection.
        ///
        /// The menu is ALWAYS offered, and "Read from here" is ALWAYS in it
        /// — greyed when there is nothing to act on. A menu item that
        /// vanishes reads as "the selection is broken"; the book reader's
        /// menu solved the same problem by keeping the item and GREYING it.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            let selection = pendingSelection
            // `UIMenuElement.title` is NONNULL (a plain String, not an
            // optional) — `UIMenu`'s own title is the nullable one.
            let extras = suggestedActions.filter {
                !$0.title.localizedCaseInsensitiveContains("copy")
            }
            return UIMenu(title: "", children: extras + [
                UIAction(
                    title: String(localized: "Read from here"),
                    image: UIImage(systemName: "play.circle"),
                    attributes: selection == nil ? [.disabled] : []
                ) { [weak self] _ in
                    guard let self, let selection else { return }
                    let slide = self.pendingSlideIndex ?? self.currentSlide
                    self.callbacks.onReadFromHere?(
                        SlideSelection(
                            selectedText: selection.selectedText,
                            blockText: selection.blockText,
                            blockOffset: selection.blockOffset,
                            slideIndex: slide
                        )
                    )
                },
                UIAction(
                    title: String(localized: "Copy"),
                    image: UIImage(systemName: "doc.on.doc"),
                    attributes: selection == nil ? [.disabled] : []
                ) { _ in
                    guard let selection else { return }
                    UIPasteboard.general.string = selection.selectedText
                }
            ])
        }

        /// Where the menu points: the selection's own rect in the
        /// interaction's view, so the arrow lands on the selected passage.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            targetRectFor configuration: UIEditMenuConfiguration
        ) -> CGRect {
            menuTargetRect
        }

        /// The menu is gone: the selection it described is stale, and a
        /// later menu must not offer it again.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            willDismissMenuFor configuration: UIEditMenuConfiguration,
            animator: UIEditMenuInteractionAnimating
        ) {
            pendingSelection = nil
            pendingSlideIndex = nil
            menuTargetRect = .null
        }

        @MainActor private func handleMessage(_ body: String) {
            if body.hasPrefix("slidechanged:") {
                let index = Int(body.dropFirst("slidechanged:".count)) ?? -1
                currentSlide = max(0, index)
                callbacks.onSlideChanged(index)
            } else if body.hasPrefix("chromeTap") {
                callbacks.onChromeTap()
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !reportedReady else { return }
            reportedReady = true
            // Fit the whole slide first — the reader chrome decides the
            // mode later; the script recomputes on every resize.
            webView.evaluateJavaScript("__snslides.setFit('page', 1)", completionHandler: nil)
            webView.evaluateJavaScript("__snslides.show(\(callbacks.startSlide))", completionHandler: nil)
            callbacks.onReady(webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Log.shared.error("BookSlides: webview failed: \(error.localizedDescription)")
        }
    }
}
