import SpeechLogic
import SwiftUI
import UniformTypeIdentifiers

/// What a book card pushes onto the navigation stack: the book's
/// IMMUTABLE id, and nothing else.
///
/// The `Book` struct itself was the navigation value before, and it is
/// `Hashable` over EVERY field it owns — the reading position, the
/// last-opened stamp, the TOC, the spine, the chapter tables. All of
/// those change WHILE the reader is open (`markOpened`, `updatePosition`,
/// the backfill passes), so the hash of a pushed value could change
/// between the tap and the push. A navigation path whose element's hash
/// moves is a path SwiftUI can no longer match — that is how a tap on
/// one book could open a different one. The id never changes, and the
/// reader looks the book up by it.
private struct BookRoute: Hashable {
    let id: UUID
}

/// Books tab (v1.4.2): the ebook library. Import via the Files picker or
/// Open-In; delete via context menu; tap opens the format's reader (epub.js
/// webview for EPUB, PDFKit for PDF).
///
/// v1.5: Apple-Books-style cover GRID with search (title/author), and the
/// mini-player's tap lands here while a book speaks — pushing the playing
/// book's reader.
struct BooksView: View {
    /// What the importer offers. `.mpeg4Audio` covers M4B/M4A/MP4 (the same
    /// UTType family), `.mp3` the ID3-chaptered MP3s, and `.audio` the Opus/Ogg
    /// containers (there is no opus/ogg system UTType — public.audio is the
    /// family the Files picker resolves them to; the store's accepted-
    /// extensions list decides what actually imports). `.epub`/`.pdf` are the
    /// read-along books. The document formats are named as IMPORTED UTTypes
    /// by their UTI or by filename extension, because several
    /// (azw3, pdb, htmlz, markdown) have
    /// no system type at all — asking for one greys the file out of the
    /// picker. The UTType list lives here rather than in BooksStore so the
    /// picker's contents and the store's accepted extensions cannot drift
    /// apart; `DocumentBook.supportedExtensions` is the single source for the
    /// document half of both.
    private static let importableBookTypes: [UTType] = {
        var types: [UTType] = [.epub, .pdf, .mpeg4Audio, .mp3, .audio]
        // By UTI first (resolves to the system's type when it has one), then
        // by extension for everything that doesn't.
        let byUTI: [String: String] = [
            "docx": "org.openxmlformats.wordprocessingml.document",
            "doc": "com.microsoft.word.doc",
            "odt": "org.oasis.opendocument.text",
            "pptx": "org.openxmlformats.presentationml.presentation",
            "odp": "org.oasis.opendocument.presentation",
            "rtf": "com.apple.rtf",
            "html": "public.html",
            "htm": "public.html",
            "md": "net.daringfireball.markdown",
            "markdown": "net.daringfireball.markdown",
            "txt": "public.plain-text",
            "text": "public.plain-text",
            "mobi": "com.apple.mobibook",
            "azw": "com.amazon.azw",
        ]
        var seen = Set<String>()
        for (ext, uti) in byUTI.sorted(by: { $0.key < $1.key }) {
            let type = UTType(importedAs: uti)
            let id = type.identifier
            guard seen.insert(id).inserted else { continue }
            types.append(type)
            _ = ext
        }
        // Extensions with no system type: named as imported UTTypes so the
        // picker shows them rather than silently hiding the file.
        for ext in DocumentBook.exoticExtensions.sorted() where !byUTI.keys.contains(ext) {
            let type = UTType(filenameExtension: ext) ?? UTType(importedAs: "org.speechnotes.\(ext)")
            guard seen.insert(type.identifier).inserted else { continue }
            types.append(type)
        }
        return types
    }()

    // App-level store (SpeechnotesApp) — BookDrop imports land on the same
    // instance, so received books appear on this shelf without a reload.
    @EnvironmentObject private var store: BooksStore
    @EnvironmentObject private var player: SpeechPlayer
    @EnvironmentObject private var audioBooks: AudioBookPlayer
    @Environment(\.isEInk) private var isEInk
    @State private var showingImporter = false
    @State private var bookToDelete: Book?
    /// Long-press "Add a goal" — pushes that book into the goal editor.
    @State private var bookToGoal: Book?
    @State private var searchText = ""
    @State private var showingRecycleBin = false
    /// Pushed reader — set by the mini-player's book jump.
    @State private var path: [BookRoute] = []

    /// Search over title/author; empty query = the whole shelf.
    private var visibleBooks: [Book] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.books }
        return store.books.filter { book in
            book.title.localizedCaseInsensitiveContains(query)
                || (book.author ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.books.isEmpty {
                    emptyState
                } else {
                    libraryGrid
                }
            }
            .navigationTitle("Books")
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Title or author"
            )
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            Haptics.tap()
                            showingRecycleBin = true
                        } label: {
                            Label(
                                "Recently Deleted\(!store.deletedBooks.isEmpty ? " (\(store.deletedBooks.count))" : "")",
                                systemImage: "trash"
                            )
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.tap()
                        showingImporter = true
                    } label: {
                        Label("Import book", systemImage: "plus")
                    }
                    .disabled(store.isImporting)
                }
            }
            .sheet(item: $bookToGoal) { goalBook in
                GoalEditorView(presetBook: goalBook) { book, start, deadline in
                    GoalStore.shared.add(book: book, start: start, deadline: deadline)
                    ToastCenter.shared.show("Goal set for \(book.title.prefix(28))")
                }
                .environmentObject(store)
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: Self.importableBookTypes,
                allowsMultipleSelection: false
            ) { result in
                handleImportResult(result)
            }
            .navigationDestination(for: BookRoute.self) { route in
                // The book is looked up BY ID at the moment the destination
                // is built, so the reader always opens the book the card
                // was — even when the shelf re-sorted or the manifest was
                // rewritten while the tap was on its way.
                if let book = store.books.first(where: { $0.id == route.id }) {
                    switch book.format {
                    // A native document opens in the same reader as an EPUB —
                    // BookWebView swaps the epub.js shell for the document's own
                    // pages; the chrome, TOC, position and TTS wiring are shared.
                    case .epub, .document: BookReaderView(book: book, store: store)
                    case .pdf: BookPDFReaderView(book: book, store: store)
                    case .audio: BookAudioReaderView(book: book, store: store)
                    case .slides: BookSlidesView(book: book, store: store)
                    }
                } else {
                    missingBook
                }
            }
            .navigationDestination(isPresented: $showingRecycleBin) {
                BooksRecycleBinView()
                    .environmentObject(store)
                    .environmentObject(audioBooks)
            }
            .onAppear {
                store.refresh()
                consumePendingBookJump()
            }
            .onReceive(NotificationCenter.default.publisher(for: .miniPlayerJumpToBook)) { notification in
                guard let idString = notification.object as? String else { return }
                consumeBookJump(idString)
            }
            .refreshable { store.refresh() }
            .overlay {
                if store.isImporting {
                    importingOverlay
                }
            }
            .alert(
                "Couldn't import book",
                isPresented: Binding(
                    get: { store.importError != nil },
                    set: { if !$0 { store.importError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.importError ?? "Unknown error.")
            }
            .alert(
                "Delete book?",
                isPresented: Binding(
                    get: { bookToDelete != nil },
                    set: { if !$0 { bookToDelete = nil } }
                ),
                presenting: bookToDelete
            ) { book in
                Button("Delete", role: .destructive) {
                    Haptics.press()
                    // Soft delete into the recycle bin — the file stays for
                    // the retention window. If the book is PLAYING right
                    // now it must stop, or a ghost session keeps sounding
                    // from a de-shelved book (synthesised books go through
                    // SpeechPlayer; an audiobook lives in the app-level
                    // AudioBookPlayer, which survives tab switches).
                    if BookPlaybackController.shared.isBookActive(book) {
                        player.stop()
                    }
                    if book.format == .audio {
                        audioBooks.stopIfPlaying(book)
                        NotificationCenter.default.post(name: .audioBookStopped, object: book.id)
                    }
                    store.delete(book)
                    bookToDelete = nil
                }
            } message: { book in
                Text("Move \"\(book.title)\" to the recycle bin? The file and its reading position stay for \(Book.recycleRetentionDays) days. Notes are not affected.")
            }
        }
    }

    // MARK: - Library

    private var libraryGrid: some View {
        ScrollView {
            if visibleBooks.isEmpty {
                noResults
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 104), spacing: 16)],
                    spacing: 20
                ) {
                    ForEach(visibleBooks) { book in
                        NavigationLink(value: BookRoute(id: book.id)) {
                            BookGridCard(book: book)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                Haptics.tap()
                                sendToBookDrop(book)
                            } label: {
                                Label("Send with BookDrop", systemImage: "wifi")
                            }
                            Button {
                                Haptics.tap()
                                bookToGoal = book
                            } label: {
                                Label("Add a goal", systemImage: "target")
                            }
                            Button(role: .destructive) {
                                bookToDelete = book
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private var noResults: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text("No books match \"\(searchText)\"")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 60)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("No books yet")
                .font(.headline)
            Text("Import an EPUB, a PDF, or an audiobook (M4B / M4A / MP3) to start reading and listening.\nYou can also open files into Speechnotes from the Files app.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Haptics.tap()
                showingImporter = true
            } label: {
                Label("Import a book", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    /// The shelf card was tapped but the book is gone (deleted while the
    /// tap was on its way). Say so instead of opening a blank reader.
    private var missingBook: some View {
        VStack(spacing: 12) {
            Image(systemName: "book.closed")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("This book is no longer on the shelf")
                .font(.headline)
            Text("It may have been deleted from another screen.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.15).ignoresSafeArea()
            VStack(spacing: 10) {
                ProgressView()
                Text("Importing book…")
                    .font(.subheadline)
            }
            .padding(20)
            .background {
                // E-Ink: opaque paper slab with an ink hairline, square.
                if isEInk {
                    EInk.surface
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.regularMaterial)
                }
            }
        }
    }

    // MARK: - Import

    /// Hands the book to the app-level BookDrop send sheet (already ticked)
    /// — the same route Storage's Books sublist and the notes list use.
    private func sendToBookDrop(_ book: Book) {
        NotificationCenter.default.post(
            name: .bookDropSendRequest,
            object: BookDropRequest(payload: .book, bookIDs: [book.id])
        )
    }

    /// The mini-player tap races the tab switch: the notification can fire
    /// before this view installs its listener, so the overlay ALSO parks the
    /// book id on the player and onAppear consumes it here.
    private func consumePendingBookJump() {
        guard let pending = player.pendingBookJumpId else { return }
        player.pendingBookJumpId = nil
        consumeBookJump(pending)
    }

    private func consumeBookJump(_ idString: String) {
        guard let id = UUID(uuidString: idString),
              store.books.contains(where: { $0.id == id }) else { return }
        // Replace the path wholesale: the reader must be ON TOP when the
        // user lands, not one more card deep in an old stack.
        path = [BookRoute(id: id)]
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            store.importError = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                // Security scope must live as long as the copy inside
                // importBook, so it is held across the await here (the
                // established ImportService pattern).
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let imported = await store.importBook(from: url) {
                    ToastCenter.shared.show("Imported \"\(imported.title.prefix(32))\"")
                }
            }
        }
    }
}

/// One cover card in the grid: cover, title, meta line. Same data discipline
/// as BookRowView — renders without touching the disk (cover loads via its
/// own .task).
private struct BookGridCard: View {
    let book: Book

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            BookCoverView(book: book, height: 150)
            Text(book.title)
                .font(.caption.weight(.medium))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
            Text(metaLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metaLine: String {
        // An unreadable book explains itself instead of looking normal.
        if let error = book.importError {
            return error
        }
        var parts = [book.authorOrFormat]
        switch book.format {
        case .epub, .document:
            if let chapters = book.spineCount {
                parts.append("\(chapters) ch")
            }
        case .pdf:
            // A scan announces itself on the shelf, so a book whose pages
            // are images doesn't look like a broken import: the shelf is
            // the first place the user would want to know that speech comes
            // from OCR rather than from the file's own text.
            if book.pdfIsScanned == true {
                parts.append("Scanned — OCR")
            }
            if book.forceOCR {
                parts.append("OCR forced")
            }
            if let chapters = book.pdfChapters, !chapters.isEmpty {
                parts.append("\(chapters.count) ch")
            } else if let pages = book.pageCount {
                parts.append("\(pages) p")
            }
        case .audio:
            if let chapters = book.audioChapters, !chapters.isEmpty {
                parts.append("\(chapters.count) ch")
            }
            if let duration = book.audioDuration, duration > 0 {
                parts.append("\(Int(duration / 60)) min")
            }
        case .slides:
            if let count = book.spineCount, count > 0 {
                parts.append("\(count) slides")
            }
        }
        return parts.joined(separator: " · ")
    }
}
