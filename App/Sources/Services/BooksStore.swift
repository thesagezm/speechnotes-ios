import Foundation
import UIKit
import PDFKit
import AVFoundation
import SpeechLogic
import SlideDeckKit

/// The Books library. Each book is a self-contained directory under
/// Documents/Books/<uuid>/ holding the original file, a manifest.json, a
/// cover image and (from the TTS phase on) cached per-chapter speech text.
///
/// Storage model matters here: one manifest PER BOOK, never one big file —
/// the notes store rewrites its whole JSON on every save flush, which is
/// fine for notes and would be wasteful next to 50 MB books. Scanning the
/// shelf means decoding a handful of tiny manifests.
@MainActor
final class BooksStore: ObservableObject {
    @Published private(set) var books: [Book] = []
    /// Binned books, most recently deleted first — the books recycle bin.
    /// Optional in the manifest (`Book.deletedAt`), so a shelf written
    /// before the bin existed decodes as an empty bin.
    var deletedBooks: [Book] {
        allBooks
            .filter { $0.isDeleted }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }
    /// Everything on disk, active or binned — the raw shelf + the bin.
    private var allBooks: [Book] = []
    @Published private(set) var isImporting = false
    @Published var importError: String?

    // MARK: - Locations
    // All static helpers are `nonisolated` so the detached manifest builder
    // can use them off the main actor.

    nonisolated static var booksDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Books", isDirectory: true)
    }

    nonisolated static func bookDirectory(_ id: UUID) -> URL {
        booksDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    nonisolated static func originalFileURL(_ book: Book) -> URL {
        bookDirectory(book.id).appendingPathComponent("original.\(book.format.fileExtension)")
    }

    /// The file a NATIVE document's virtual spine name answers from — the
    /// import-persisted parse under the book's own `doc/` directory:
    /// `cover` → `doc/cover.html`, `chapter-N` → `doc/chapter-N.html`,
    /// `img/<name>` → `doc/img/<name>`. These are the names the reader's
    /// scheme handler serves (`bookscheme://book/<uuid>/<name>`) and the
    /// names the manifest's spine and TOC hrefs carry, exactly like the
    /// Linux reader's `ServedBookDoc::read`. nil for anything else, and a
    /// name that tries to climb out of `doc/` (`..`, absolute) is refused —
    /// the names come from book content and the handler trusts nothing.
    nonisolated static func documentFileURL(_ bookID: UUID, virtualName: String) -> URL? {
        let doc = bookDirectory(bookID).appendingPathComponent("doc", isDirectory: true)
        let components = virtualName.split(separator: "/")
        guard !components.isEmpty,
              components.allSatisfy({ $0 != "." && $0 != ".." && $0 != "" }) else { return nil }
        if virtualName == "cover" {
            return doc.appendingPathComponent("cover.html")
        }
        if components.count == 2, components[0] == "img" {
            return doc.appendingPathComponent("img/\(components[1])")
        }
        if virtualName.hasPrefix("chapter-"), components.count == 1,
           let index = Int(String(components[0].dropFirst("chapter-".count))), index >= 0 {
            return doc.appendingPathComponent("chapter-\(index).html")
        }
        return nil
    }

    /// The content type a native document's virtual name carries: the image
    /// file's own from its extension, `application/xhtml+xml` for the page
    /// shapes, nothing for a name that answers no file.
    nonisolated static func documentMime(forVirtualName virtualName: String) -> String? {
        if virtualName.hasPrefix("img/") {
            switch (virtualName as NSString).pathExtension.lowercased() {
            case "png": return "image/png"
            case "jpg", "jpeg": return "image/jpeg"
            case "gif": return "image/gif"
            case "bmp", "dib": return "image/bmp"
            case "webp": return "image/webp"
            case "svg": return "image/svg+xml"
            default: return "application/octet-stream"
            }
        }
        if virtualName == "cover" || virtualName.hasPrefix("chapter-") {
            return "application/xhtml+xml"
        }
        return nil
    }

    /// The audio book's file, resolved to whatever name it actually carries.
    /// New imports store `original.<true extension>` (AVURLAsset needs a real
    /// container extension to read metadata/chapters/covers); books imported
    /// before round 5 still have `original.audio`, which keeps playing but
    /// parses as nothing. Probing is one small directory listing, only for
    /// the audio format.
    nonisolated static func resolveAudioOriginalURL(book: Book) -> URL {
        let dir = bookDirectory(book.id)
        for ext in ["m4b", "m4a", "mp3", "mp4", "opus", "ogg", "oga"]
        where FileManager.default.fileExists(atPath: dir.appendingPathComponent("original.\(ext)").path) {
            return dir.appendingPathComponent("original.\(ext)")
        }
        return dir.appendingPathComponent("original.audio")
    }

    /// True when the file is an Ogg container — "OggS" magic, or one of the
    /// Ogg extensions when the bytes cannot be read. iOS has no Ogg demuxer
    /// at all, so this is the file that will never play here, whatever is
    /// inside it.
    nonisolated static func isOggContainer(_ url: URL) -> Bool {
        if let head = slice(of: url, from: 0, length: 4),
           head.count == 4,
           head[0] == 0x4F, head[1] == 0x67, head[2] == 0x67, head[3] == 0x53 {
            return true  // "OggS"
        }
        let ext = url.pathExtension.lowercased()
        return ext == "ogg" || ext == "oga" || ext == "opus"
    }

    /// Legacy `original.audio` → sniffed true extension (ID3 head → mp3,
    /// otherwise the MPEG-4 family → m4b). Renames once, at the manifest
    /// backfill, so AVURLAsset can actually read the file.
    nonisolated private static func renameLegacyAudioFileIfNeeded(book: Book, directory: URL) {
        let legacy = directory.appendingPathComponent("original.audio")
        guard book.format == .audio, FileManager.default.fileExists(atPath: legacy.path) else { return }
        guard let handle = try? FileHandle(forReadingFrom: legacy) else { return }
        let head = handle.readData(ofLength: 16)
        try? handle.close()
        let isMP3 = head.starts(with: [0x49, 0x44, 0x33]) // "ID3"
        let target = directory.appendingPathComponent("original.\(isMP3 ? "mp3" : "m4b")")
        guard !FileManager.default.fileExists(atPath: target.path) else {
            try? FileManager.default.removeItem(at: legacy)
            return
        }
        try? FileManager.default.moveItem(at: legacy, to: target)
    }

    nonisolated static func coverFileURL(_ book: Book) -> URL {
        bookDirectory(book.id).appendingPathComponent("cover.jpg")
    }

    /// The deck thumbnail's marker file: it says the shelf picture IS the
    /// deck's own first slide.
    ///
    /// The backfill reads it. A deck imported before the first-slide
    /// thumbnail existed carries the SYNTHESIZED tile, and the tile says
    /// nothing about the deck — so the marker is what tells the backfill
    /// "this deck still wants its real picture". "failed" is written when a
    /// render failed once, so a deck that cannot be rasterized never costs
    /// a parse on every launch.
    nonisolated private static func deckThumbnailMarkerURL(_ id: UUID) -> URL {
        bookDirectory(id).appendingPathComponent("cover.kind")
    }

    nonisolated private static func markDeckThumbnail(_ id: UUID) {
        try? "slide".write(
            to: deckThumbnailMarkerURL(id),
            atomically: true,
            encoding: .utf8
        )
    }

    nonisolated private static func markDeckThumbnailFailed(_ id: UUID) {
        try? "failed".write(
            to: deckThumbnailMarkerURL(id),
            atomically: true,
            encoding: .utf8
        )
    }

    /// Whether this deck still wants its first-slide thumbnail.
    nonisolated private static func needsDeckThumbnail(_ id: UUID) -> Bool {
        guard let text = try? String(
            contentsOf: deckThumbnailMarkerURL(id),
            encoding: .utf8
        ) else {
            // No marker at all: a deck imported before the thumbnail
            // existed, or one whose render has not been tried yet.
            return true
        }
        return text != "slide" && text != "failed"
    }

    /// Cancellation token for the in-flight shelf backfill. Replaced per
    /// pass; the watchdog cancels the current one when it sees the main
    /// thread blocked.
    private var backfillCancellation: BookBackfillCancellation = BookBackfillCancellation()

    /// One backfill pass's cancellation token.
    final class BookBackfillCancellation {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    }

    /// Called by the HangWatchdog: abandon the current shelf pass so the
    /// main thread stops competing with it, and clear the one-shot flag so
    /// the next shelf open tries again (a cancelled pass is not a completed
    /// one).
    func cancelShelfBackfill() {
        guard !backfillCancellation.isCancelled else { return }
        backfillCancellation.cancel()
        didBackfillLegacyBooks = false
        Log.shared.info("BooksStore: shelf backfill cancelled by the hang watchdog — will retry next open")
    }

    // MARK: - Audiobook parse slices

    /// How much of an audiobook the chapter readers look at: moov sits at
    /// the head (+faststart) or the tail (plain ffmpeg), so head+tail is
    /// enough for anything real. The old code mapped the WHOLE file, which
    /// on a 266 MB m4b was seconds of page faults on the utility queue —
    /// the "tap any book and the app freezes" report.
    nonisolated static let audioParseHeadBytes = 8 * 1024 * 1024
    nonisolated static let audioParseTailBytes = 8 * 1024 * 1024

    /// Chapter-reader REVISION — stamped into every manifest the backfill
    /// writes (Book.audioReaderRev). Bump when the chapter parse changes
    /// shape; manifests below the current rev get ONE repair pass even if
    /// their `-verified` terminal stamp says otherwise. Rev 1 = the adaptive
    /// moov slice (Dune's 16.3 MB faststart moov sat past the old 8 MB cut).
    /// Rev 2 = Ogg/Opus artwork extraction. Every existing Opus book was
    /// stamped `ogg-chapters-verified` (or `ogg-uniform-verified`) by rev 1,
    /// and WITHOUT the bump those terminal stamps would keep the new cover
    /// reader away from the books already on the shelf — the same repair
    /// pass that carried the Dune moov fix to the existing library.
    nonisolated static let audioReaderRev = 2

    /// The REVISION of the table-of-contents parser that writes a book's
    /// manifest. 2 = the stack parser: every container row survives (a
    /// Volume, a Part, a Chapter), the rows are in the document's order,
    /// and every row carries its `#anchor` and its spine index.
    ///
    /// The counter is stamped into the manifest, so an ALREADY-IMPORTED
    /// book is repaired once — on the next shelf pass — instead of needing
    /// a re-import. (The Linux app's `TOC_VERSION = 2`, ported.)
    nonisolated static let tocVersion = 2

    /// Hard ceiling on the ADAPTIVE MP4 head read (`audioChapterHeadSlice`):
    /// a faststart file whose moov exceeds the 8 MB default gets re-read to
    /// fit its declared moov end, never past this. Metadata can be
    /// pathological (ilst artwork, ffmpeg's per-sample stsz — Dune's moov is
    /// 16.3 MB), and the head read stays a BOUNDED slice, never a whole-file
    /// map (the documented device freeze).
    nonisolated static let audioChapterHeadCeilingBytes = 64 * 1024 * 1024

    /// The head slice for MP4/ID3 chapter parsing: the 8 MB default, grown
    /// when the probe shows `moov` at the head whose declared end runs past
    /// the default — slice to fit moov exactly (capped by the ceiling).
    ///
    /// Without this a faststart book with a big moov parses to ZERO
    /// chapters: `chaptersFromMP4` refuses the overrunning box, the tail
    /// slice is pure mdat (no chpl signature), and the manifest degrades to
    /// the "single" placeholder — no TOC on the shelf or in the reader
    /// (the user's Dune, 55 chapters, all missed: moov 16,269,487 bytes vs
    /// an 8,388,608-byte cut, chpl at +15.5 MB).
    nonisolated static func audioChapterHeadSlice(of url: URL) -> Data? {
        guard let probe = slice(of: url, from: 0, length: 4096) else { return nil }
        if let moovEnd = AudiobookChapters.moovEndOffset(inHead: probe),
           moovEnd > audioParseHeadBytes {
            return slice(of: url, from: 0, length: min(moovEnd, audioChapterHeadCeilingBytes))
        }
        return slice(of: url, from: 0, length: audioParseHeadBytes)
    }

    /// `length` bytes starting at `from`, clamped to the file's size.
    nonisolated static func slice(of url: URL, from offset: Int64, length: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard offset >= 0 else { return nil }
        let start = UInt64(offset)
        guard let size = try? handle.seekToEnd(), start < size else { return nil }
        try? handle.seek(toOffset: start)
        let want = UInt64(max(0, length))
        return handle.readData(ofLength: Int(min(want, size - start)))
    }

    nonisolated static func fileSize(of url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 ?? 0
    }

    /// Cached speech text for one chapter (written by the TTS phase; the
    /// reader path never has to re-extract a chapter it already spoke).
    nonisolated static func speechTextURL(_ book: Book, chapterIndex: Int) -> URL {
        bookDirectory(book.id)
            .appendingPathComponent("text", isDirectory: true)
            .appendingPathComponent(String(format: "%04d.txt", chapterIndex))
    }

    /// Read-along page-sync sidecar for PDF chapters: where each page's text
    /// starts (UTF-16) inside the chapter's speech text, so the reader can
    /// auto-scroll the PDFView to the sounding page.
    nonisolated static func speechTextOffsetsURL(_ book: Book, chapterIndex: Int) -> URL {
        bookDirectory(book.id)
            .appendingPathComponent("text", isDirectory: true)
            .appendingPathComponent(String(format: "%04d.pages.json", chapterIndex))
    }

    nonisolated static func manifestURL(_ id: UUID) -> URL {
        bookDirectory(id).appendingPathComponent("manifest.json")
    }

    /// For the Settings → Storage usage breakdown.
    nonisolated static func directorySize() -> Int64 {
        ExportsStore.directorySize(booksDirectory)
    }

    // MARK: - Shelf

    /// Called on tab open — never at launch (LiveContainer launch hygiene:
    /// no file I/O inside the first render).
    ///
    /// MANIFEST DECODE ONLY: each book is one small manifest.json, so the
    /// shelf is a directory listing plus N tiny decodes — cheap. The audio
    /// backfill below used to re-open every pending audiobook's FULL FILE
    /// (a memory map of the whole m4b, an AVURLAsset duration load, a sync
    /// chapterMetadataGroups, then a complete top-level box walk touching
    /// every mdat chunk). For a 266 MB book that was seconds of wall time
    /// on a utility queue competing with the main thread's I/O — the
    /// "tapping any book freezes the app" report. The audio backfill is
    /// now ONE BOOK PER LAUNCH (oldest first) and everything else about it
    /// is unchanged.
    private var watchdogObserverInstalled = false

    private func installWatchdogObserverOnce() {
        guard !watchdogObserverInstalled else { return }
        watchdogObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: .hangWatchdogFired,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.cancelShelfBackfill() }
        }
    }

    func refresh() {
        installWatchdogObserverOnce()
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: Self.booksDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return }
        var shelf: [Book] = []
        for dir in dirs {
            let manifest = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifest),
                  let book = try? JSONDecoder().decode(Book.self, from: data) else { continue }
            shelf.append(book)
        }
        allBooks = shelf.sorted(by: Self.shelfOrder)
        books = allBooks.filter { !$0.isDeleted }
        pruneExpiredBooks()
        backfillMissingBooks(maxAudioBooks: 2)
        migrateLegacyDocumentBooksToFoliate()
    }

    /// The shelf's order: most recently opened first, then most recently
    /// added, and — for books that tie on both — by title and then by id.
    ///
    /// The tie-break is not decoration. `Array.sorted` is NOT stable, so
    /// a comparator that only looks at the date lets two books that share
    /// a date swap places from one refresh to the next — and the shelf
    /// grid re-sorts UNDER the reader's finger. A deterministic order
    /// means the card the finger lands on is the card the finger aimed
    /// at.
    static func shelfOrder(_ lhs: Book, _ rhs: Book) -> Bool {
        let leftKey = lhs.lastOpenedAt ?? lhs.addedAt
        let rightKey = rhs.lastOpenedAt ?? rhs.addedAt
        if leftKey != rightKey { return leftKey > rightKey }
        if lhs.title != rhs.title { return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    /// One backfill pass per launch: PDFs/EPUBs imported before covers,
    /// spine lists or nested TOCs existed get them filled in, and
    /// `maxAudioBooks` (default 2) audio books get their manifest re-read
    /// from the file. One detached pass, then the shelf refreshes.
    ///
    /// The audio re-read is the expensive one — 8 MB of head plus 8 MB of
    /// tail per book, an AVFoundation metadata probe, and two metadata waits
    /// that can block for seconds each — so it is capped and deferred behind
    /// everything else. The cap is deliberately small: this pass is not on a
    /// critical path, it runs detached, and a shelf with N broken audio books
    /// repairs one or two per launch rather than seconds of I/O every launch.
    /// Books carrying a synthesized `ogg-uniform` chapter table sort first, so
    /// a repair the user can SEE is never starved by a legacy book that only
    /// misses cover art.
    private var didBackfillLegacyBooks = false

    private func backfillMissingBooks(maxAudioBooks: Int = 2) {
        guard !didBackfillLegacyBooks else { return }
        let pending = books.filter { book in
            (book.format == .pdf && (!book.hasCover || book.pdfChapters == nil))
                || (book.format == .epub && book.spine == nil)
                // Round 6: epubs with a FLAT toc (every depth nil — parsed
                // before the drop-down TOC existed) get one re-parse so the
                // tree can render.
                //
                // The TOC PARSER's revision covers the same ground and more:
                // a manifest written by the old parser lost every container
                // row (a Volume, a Part, a Chapter) and every section
                // anchor — the Nelson report — and no depth test can see
                // that, because the old parser's rows DID carry a depth. So
                // the version counter is the gate: below 2 → re-read once,
                // write back with 2, never again.
                || (book.format == .epub && book.spine != nil
                    && book.tocVersion < BooksStore.tocVersion)
                // v1.7.2: office-normalized books imported before the
                // document-cover work have no shelf thumbnail — one cheap
                // re-look gives them the synthesized tile.
                || (book.format == .epub && !book.hasCover && Self.isOfficeDocument(book.originalFileName))
                // v1.7.1: books imported before the chapter-TRACK parser and
                // the awaited-metadata cover fix need one re-read of their
                // manifest — single-chapter audio with a "chpl" source that
                // never had chpl, and cover-less M4Bs that do carry art.
                // Round 5: also every audio book whose manifest was read from
                // a file AVURLAsset could not parse (the .audio extension).
                //
                // "-verified" is the terminal stamp the backfill writes after
                // ONE re-read: without it a chapter-less or cover-less book
                // matched this filter forever and its whole-file manifest
                // build re-ran at every launch (the device log's repeated
                // "Harry Potter" import and its 8–35 s main-thread hangs).
                // The stamp gates the WHOLE audio clause, cover included —
                // a file with no embedded art will never grow one, and
                // re-walking 300 MB to confirm that is the hang, not a fix.
                || (book.format == .audio
                    && (book.audioChapterSource?.hasSuffix("-verified") != true
                        // Rev counter beats the terminal stamp: a book whose
                        // manifest was built by a pre-rev-1 reader (the 8 MB
                        // moov cut) may be fully stamped yet chapter-less —
                        // ONE re-read with the current reader, then the stamp
                        // below retires it for good.
                        || (book.audioReaderRev ?? 0) < BooksStore.audioReaderRev)
                    && (!book.hasCover
                        || book.audioChapterSource == nil
                        || book.audioChapterSource == "single"
                        || book.audioChapterSource == "chpl"
                        || book.audioChapterSource == "mp4"
                        || book.audioChapterSource == "id3"
                        // Books whose Ogg read ran before the summary
                        // scanner could assemble a multi-page OpusTags
                        // packet: their chapters were synthesized uniform
                        // even when the file carried real marks. One
                        // bounded re-read either upgrades them to the real
                        // table or re-stamps them verified.
                        || book.audioChapterSource == "ogg-uniform"
                        // Pre-rev-1 manifests match via the rev clause above
                        // regardless of which source they froze with.
                        || (book.audioReaderRev ?? 0) < BooksStore.audioReaderRev))
                // Documents imported before the native-cover fallback and the
                // synthesized tile existed had NOTHING to heal them: this
                // filter had no .document clause at all, so a cover-less
                // document sat on the format glyph forever. The repair is
                // cheap (one header read for the mobi family, a drawn tile
                // otherwise) and runs with the other non-audio formats.
                || (book.format.isDocument && !book.hasCover)
                // A deck's shelf picture is its OWN FIRST SLIDE. The
                // filter had no .slides clause at all (a deck is not
                // .isDocument), so every deck imported before the
                // first-slide thumbnail existed — and every deck whose
                // picture is still the synthesized tile — was never
                // re-looked. The marker file says whether the deck
                // already has its real picture, so a deck that renders
                // once is never parsed again.
                || (book.format.isSlides && Self.needsDeckThumbnail(book.id))
        }
        guard !pending.isEmpty else { return }
        didBackfillLegacyBooks = true
        // Audio books: oldest added first, at most `maxAudioBooks`. Other
        // formats are cheap (a page render, a spine parse) and all go.
        let orderedPending = pending
        let capped: [Book] = {
            let others = orderedPending.filter { $0.format != .audio }
            let audio = orderedPending.filter { $0.format == .audio }
                // A book with a synthesized uniform table has chapters the
                // user can SEE are wrong, so it outranks the older books the
                // cap would otherwise pick first — otherwise a shelf full of
                // legacy books starves the repair for launch after launch.
                .sorted { lhs, rhs in
                    let lhsUniform = lhs.audioChapterSource == "ogg-uniform"
                    let rhsUniform = rhs.audioChapterSource == "ogg-uniform"
                    if lhsUniform != rhsUniform { return lhsUniform }
                    return lhs.addedAt < rhs.addedAt
                }
                .prefix(maxAudioBooks)
            return others + audio
        }()
        // Cancellable: if the HangWatchdog sees the main thread blocked
        // while this pass runs (a slow PDF render, a cold disk), the pass
        // is abandoned instead of continuing to compete for I/O — the
        // freeze stops being terminal. The audit's AP2 guard applies:
        // this loop checks the token between books, not per byte.
        let cancellation = BookBackfillCancellation()
        backfillCancellation = cancellation
        Task.detached(priority: .utility) { [weak self] in
            for var book in capped {
                if cancellation.isCancelled { break }
                let dir = BooksStore.bookDirectory(book.id)
                switch book.format {
                case .pdf:
                    guard let document = PDFDocument(url: dir.appendingPathComponent("original.pdf")),
                          document.pageCount > 0 else { continue }
                    if !book.hasCover, let page = document.page(at: 0),
                       let data = Self.renderPDFCover(page: page) {
                        try? data.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                        book.hasCover = true
                    }
                    // Books imported before v1.5 have no chapter list — the
                    // outline/heading/page-range resolver fills it in here.
                    if book.pdfChapters == nil {
                        let resolved = PdfText.resolveChapters(in: document)
                        if !resolved.chapters.isEmpty {
                            book.pdfChapters = resolved.chapters
                            book.pdfChapterSource = resolved.source
                        }
                    }
                    // One scan probe per book, stamped the first time the
                    // watermark-aware detector sees it (nil = never probed).
                    // The shelf's "Scanned — OCR" row and the reader's
                    // force-OCR toggle both read this flag; the per-page
                    // decision itself always re-tests the page, so a false
                    // stamp here costs nothing at playback time.
                    if book.pdfIsScanned == nil {
                        let verdict = PdfScanDetector.verdict(in: document)
                        book.pdfIsScanned = verdict.needsOCR
                        Log.shared.info("BooksStore: scan probe «\(book.title)» — \(verdict.reason)")
                    }
                case .audio:
                    // Round 5: legacy books kept their file as original.audio
                    // — an extension AVURLAsset cannot map to a container
                    // parser, so title/chapters/duration/cover all read back
                    // empty while playback (content-sniffing AVAudioPlayer)
                    // kept working. Give the file its true extension, then
                    // re-read the manifest from it.
                    Self.renameLegacyAudioFileIfNeeded(book: book, directory: dir)
                    // A synthesized uniform table must be DROPPED before the
                    // re-read: buildAudioManifest only fills chapters when
                    // `audioChapters == nil`, so re-reading a book that still
                    // carries its half-hour table skipped the whole Ogg block
                    // and stamped the book `ogg-uniform-verified` — terminal,
                    // never retried, the real marks never applied. This is the
                    // one case where the stored chapters are known-wrong
                    // rather than known-best.
                    if book.audioChapterSource == "ogg-uniform" {
                        book.audioChapters = nil
                        book.audioChapterSource = nil
                    }
                    // Pre-rev-1 manifests may hold the "single" placeholder
                    // (or a cover-only re-read's stale table) from the 8 MB
                    // moov cut — buildAudioManifest only fills chapters when
                    // `audioChapters == nil`, so drop the suspect table the
                    // same way the ogg-uniform branch does and let the
                    // adaptive slice parse it for real.
                    if (book.audioReaderRev ?? 0) < BooksStore.audioReaderRev,
                       book.audioChapters?.count ?? 0 <= 1 {
                        book.audioChapters = nil
                        if book.audioChapterSource == "single"
                            || book.audioChapterSource?.hasPrefix("single") == true {
                            book.audioChapterSource = nil
                        }
                    }
                    let refreshed = Self.buildAudioManifest(book: book, directory: dir)
                    book = refreshed
                    // TERMINAL STAMP. One verified re-read is the contract:
                    // suffix the source so the pending filter above never
                    // matches this book again — whatever was missing (a
                    // chapter track, embedded art) is what the file has.
                    book.audioChapterSource = (book.audioChapterSource ?? "single") + "-verified"
                    book.audioReaderRev = BooksStore.audioReaderRev
                    // The re-import loop the device logs kept showing can
                    // only mean this stamp never landed; make the write (or
                    // its failure) visible in the next device log.
                    Log.shared.info("BooksStore: backfill stamped «\(book.title)» → \(book.audioChapterSource ?? "?"), \(book.audioChapters?.count ?? 0) chapter(s)")
                case .epub:
                    guard let data = try? Data(contentsOf: dir.appendingPathComponent("original.epub"), options: .mappedIfSafe),
                          let info = try? EpubParser.parse(archive: data), !info.spine.isEmpty else { continue }
                    book.spine = info.spine
                    book.spineCount = info.spine.count
                    if book.tocVersion < BooksStore.tocVersion {
                        // The stack parser's rows: every CONTAINER keeps its
                        // own row (a Volume, a Part, a Chapter), the rows are
                        // in the document's order, and every row carries its
                        // `#anchor` and the spine index of the document it
                        // names. depth rides along — without it the reader's
                        // drop-down TOC tree cannot render, and the manifest
                        // was the one place the nesting was lost.
                        book.toc = info.toc.map { entry in
                            BookTocEntry(label: entry.label, href: entry.href,
                                         spineIndex: entry.spineIndex, depth: entry.depth,
                                         fragment: entry.fragment)
                        }
                        // The stamp is written even when the book has no
                        // contents at all — otherwise a book with no TOC
                        // would be re-read on every launch forever.
                        book.tocVersion = BooksStore.tocVersion
                    }
                    if !book.hasCover, Self.isOfficeDocument(book.originalFileName),
                       let tile = Self.synthesizeDocCover(title: book.title, fileName: book.originalFileName) {
                        try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                        book.hasCover = true
                    }
                case .slides:
                    // The deck's shelf picture is its FIRST SLIDE — the
                    // same slide the reader opens on, drawn by the same
                    // document the reader draws. The render needs the main
                    // actor (the webview does), so it hops over; the parse
                    // stays off-main inside the renderer.
                    if Self.needsDeckThumbnail(book.id) {
                        if let jpeg = await DeckThumbnailRenderer.firstSlideJPEG(
                            bookDirectory: dir,
                            format: book.format
                        ) {
                            try? jpeg.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                            Self.markDeckThumbnail(book.id)
                            book.hasCover = true
                        } else {
                            // The render failed: keep whatever picture the
                            // deck has (the synthesized tile), and do not
                            // try again — a deck that cannot be
                            // rasterized must not cost a parse on every
                            // launch.
                            if !book.hasCover, Self.isOfficeDocument(book.originalFileName),
                               let tile = Self.synthesizeDocCover(title: book.title, fileName: book.originalFileName) {
                                try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                                book.hasCover = true
                            }
                            Self.markDeckThumbnailFailed(book.id)
                        }
                    }
                case .document:
                    // The parse is not re-run (the manifest's spine/TOC are
                    // complete), but a cover-less document gets the same
                    // repair the import gives a fresh one: the native
                    // parser's mobi cover read first (the engine's mobi
                    // getCover follows only the EXTH offsets), then the
                    // synthesized tile. Before this clause existed the
                    // filter never matched a document, so a cover-less one
                    // sat on the format glyph forever.
                    if !book.hasCover {
                        let source = dir.appendingPathComponent("original.\(book.format.fileExtension)")
                        if let cover = Self.nativeDocumentCover(ext: book.format.fileExtension, fileURL: source) {
                            try? cover.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                            book.hasCover = true
                        } else if let tile = Self.synthesizeDocCover(title: book.title, fileName: book.originalFileName) {
                            try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                            book.hasCover = true
                        }
                    }
                }
                if let manifest = try? JSONEncoder().encode(book) {
                    try? manifest.write(to: BooksStore.manifestURL(book.id), options: .atomic)
                }
            }
            await MainActor.run { [weak self] in
                self?.refresh()
            }
        }
    }

    // MARK: - Foliate migration (legacy document books)

    /// One pass per launch: every headless document imported before the
    /// foliate engine (docRenderer nil) gets ONE foliate parse and the
    /// manifest re-stamp — the reader then opens the book's ORIGINAL file
    /// with the Linux reader's viewer instead of the persisted-pages
    /// pipeline, and the chapter buttons navigate in-renderer. Books the
    /// engine could not parse at import (docRenderer "pages" — the Swift
    /// fallback) are terminal: the engine already had its one try.
    ///
    /// Sequential, one book at a time — each pass owns a hidden webview for
    /// the walk, released before the next starts (the import parse's RAM
    /// discipline). Runs off the shelf refresh, after the backfill, so a
    /// launch's first paints never wait on it.
    private var didMigrateFoliateBooks = false
    private var foliateMigrationInFlight = false

    private func migrateLegacyDocumentBooksToFoliate() {
        guard !didMigrateFoliateBooks, !foliateMigrationInFlight else { return }
        // EVERY document book the engine has not yet had its try at: the
        // books that predate the flag, and the books imported while the
        // engine's own bytes route was broken (they were stamped "pages"
        // without the engine ever opening them — the reader showed the
        // pre-parsed pages, which cannot navigate).
        let pending = books.filter {
            $0.format.isDocument && !$0.docEngineTried && $0.importError == nil
        }
        guard !pending.isEmpty else { return }
        didMigrateFoliateBooks = true
        foliateMigrationInFlight = true
        Log.shared.info("BooksStore: foliate migration — \(pending.count) document book(s) to verify")
        Task { @MainActor in
            var migrated = 0
            for book in pending {
                if await Self.foliateMigrate(book: book) { migrated += 1 }
            }
            foliateMigrationInFlight = false
            if migrated > 0 {
                Log.shared.info("BooksStore: foliate migration finished — \(migrated)/\(pending.count) migrated")
                refresh()
            }
        }
    }

    @MainActor private static func foliateMigrate(book: Book) async -> Bool {
        let dir = bookDirectory(book.id)
        let source = dir.appendingPathComponent("original.\(book.format.fileExtension)")
        guard FileManager.default.fileExists(atPath: source.path) else {
            // No original to open — the book keeps whatever it had.
            return false
        }
        do {
            let result = try await DocumentParseService.probe(
                fileExtension: book.format.fileExtension,
                sourceURL: source
            )
            guard result.sectionCount > 0 else { return false }
            var updated = book
            // The pages spine's cover entry ("cover" at index 0) shifted
            // every saved position forward by one — the engine's spine is
            // 1:1 with its sections, so a resume lands on the same TEXT
            // chapter only if that offset comes off. The doc@ pseudo-CFI is
            // not a foliate CFI; the fraction survives.
            let hadCoverPage = book.spine?.first == "cover"
            var position = book.position
            if hadCoverPage {
                // Copy first: the read and write touch the same nested
                // property in one statement — an exclusivity violation the
                // CI compile rejects.
                let idx = position?.chapterIndex ?? 0
                position?.chapterIndex = max(0, idx - 1)
            }
            position?.cfi = nil
            var hasCover = book.hasCover
            if let coverData = result.coverData {
                try? coverData.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                hasCover = true
            } else if !hasCover,
                      let cover = nativeDocumentCover(ext: book.format.fileExtension, fileURL: source) {
                // The engine's mobi getCover follows only the EXTH cover and
                // thumbnail offsets; the native parser also falls through to
                // the first image record. One bounded look before the tile.
                try? cover.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                hasCover = true
            }
            updated.spine = (0..<result.sectionCount).map { "chapter-\($0)" }
            updated.spineCount = result.sectionCount
            // Stale TOC rows point at the pages spine's indexes — a cover
            // shift makes every one of them one chapter off, so the engine's
            // own contents replace them when the format carries some, and a
            // TOC-less format drops the stale rows outright (the reader
            // shell reports the book's own contents as the fallback).
            if !result.toc.isEmpty {
                updated.toc = result.toc
            } else if hadCoverPage {
                updated.toc = nil
            }
            updated.hasCover = hasCover
            updated.docRenderer = "foliate"
            updated.docEngineTried = true
            updated.position = position
            if let title = result.title, !title.isEmpty { updated.title = title }
            if let author = result.author, !author.isEmpty { updated.author = author }
            // Parity with the fresh-import path, which never leaves a
            // document cover-less: if neither the engine nor the native
            // parser produced one, a migration still synthesizes the tile
            // — it must not leave the shelf tile WORSE than importing the
            // same file today would (the fresh import synthesizes at the
            // same spot). The tile gets the settled title, which is why
            // this waits for the resolution above.
            if !updated.hasCover,
               let tile = synthesizeDocCover(title: updated.title, fileName: book.originalFileName) {
                try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                updated.hasCover = true
            }
            // The pre-parsed pages are dead weight now: the engine renders
            // the ORIGINAL file, so nothing reads doc/ any more. (Only on
            // the success path — a refused book keeps its pages renderer
            // and needs them.)
            let docDir = dir.appendingPathComponent("doc", isDirectory: true)
            try? FileManager.default.removeItem(at: docDir)
            let data = try JSONEncoder().encode(updated)
            try data.write(to: manifestURL(book.id), options: .atomic)
            Log.shared.info("BooksStore: migrated «\(book.title)» to the foliate renderer — \(result.sectionCount) section(s)")
            return true
        } catch {
            // The engine refuses this file (DRM, an exotic PDB). The old
            // pipeline still renders it — but the refusal is remembered, so
            // the book is not asked again on the next launch.
            var updated = book
            updated.docEngineTried = true
            if let data = try? JSONEncoder().encode(updated) {
                try? data.write(to: manifestURL(book.id), options: .atomic)
            }
            Log.shared.info("BooksStore: the foliate engine refused «\(book.title)» — \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Import

    /// Imports one book from a URL the caller already holds security scope
    /// for (the fileImporter pattern used across the app). The copy is
    /// synchronous and fast (one sequential file); the metadata parse and
    /// cover extraction run detached so a slow/corrupt file can never block
    /// the UI. Metadata failure downgrades to a filename-titled book — a
    /// book that parses badly is still a book. Returns the imported book,
    /// or nil when the copy/manifest write failed (importError is set).
    @discardableResult
    func importBook(from sourceURL: URL) async -> Book? {
        isImporting = true
        defer { isImporting = false }

        let ext = sourceURL.pathExtension.lowercased()
        let format: BookFormat?
        switch ext {
        case "epub": format = .epub
        case "pdf": format = .pdf
        // Audiobooks: the containers that carry chapters. M4B/M4A/MP4 are
        // MPEG-4, an MP3 uses ID3 CHAP frames. Opus (.opus) and Ogg Vorbis
        // (.ogg/.oga) join them in this round: they are the format Google
        // Books / Libby hand out when a store book has no DRM-less M4B, and
        // refusing them was a "the importer skipped my book" report.
        case "m4b", "m4a", "mp4", "mp3", "opus", "ogg", "oga": format = .audio
        // Slide decks are DECKS, not documents: the file is kept whole
        // (original.pptx) and the deck reader opens it — the same rule the
        // Linux reader follows ("the deck is shown as the deck, never
        // converted"). The deck family rides BookFormat.deckExtensions.
        case _ where BookFormat.deckExtensions.contains(ext): format = .slides(ext)
        // The headless documents (DocumentBook) split by family. The OFFICE
        // set still normalizes to EPUB at import (DocumentEpubConverter) —
        // the reader, the TOC and the TTS spine pipeline all consume the
        // generated EPUB unchanged. The mobipocket/Kindle family,
        // FictionBook, RTF, HTML/HTMLZ and plain-text/Markdown instead KEEP
        // their file whole (original.<ext>) and parse it with the foliate
        // engine — the Linux reader's architecture, where the import and the
        // reader share one parse: doc/chapter-N.html lands as the TTS text
        // source, and the reader views the ORIGINAL file with the foliate
        // viewer (docRenderer "foliate"). A file the engine cannot open
        // falls back to the pre-foliate Swift parse (docRenderer "pages").
        case _ where DocumentBook.canNormalize(ext):
            format = BookFormat.documentExtensions.contains(ext) ? .document(ext) : .epub
        default:
            format = nil
        }
        guard let format else {
            importError = "Unsupported book format: .\(ext)"
            return nil
        }

        let id = UUID()
        let dir = Self.bookDirectory(id)
        // What a NATIVE document import hands the manifest builder below:
        // the spine, the TOC snapshot, the cover stamp and the parse's own
        // title/author. Everything the parse determines that buildManifest
        // cannot re-derive from the disk layout alone (the toc labels come
        // from the parse, not the doc/ file list).
        var documentImport: DocumentImportBits?
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Audio books keep their TRUE extension (original.m4b, not
            // original.audio): AVURLAsset maps a URL to its container parser
            // largely by extension, and a file named .audio made every
            // metadata/chapter/cover read come back empty (while AVAudioPlayer,
            // which sniffs content, kept playing fine — hiding the damage).
            // Headless documents need the same rule for the same reason: the
            // reader's scheme handler and the TTS chapter reader both resolve
            // original.<format.fileExtension>.
            let destinationExtension = format.fileExtension
            let destination = dir.appendingPathComponent("original.\(destinationExtension)")
            if format.isSlides {
                // A deck keeps its file WHOLE — no EPUB conversion. The
                // manifest build below parses the deck once for the slide
                // count, the per-slide TOC and the deck's own title/author.
                do {
                    try FileManager.default.copyItem(at: sourceURL, to: destination)
                } catch {
                    importError = "Could not copy \"\(sourceURL.lastPathComponent)\": \(error.localizedDescription)"
                    try? FileManager.default.removeItem(at: dir)
                    return nil
                }
            } else if case .document(let docExt) = format {
                // A headless document keeps its file WHOLE (original.<ext>)
                // and is RENDERED by the foliate engine from that original
                // file — the Linux reader's architecture, where the importer
                // and the view run on one engine. The import asks the engine
                // what the book IS (title, author, section count, the book's
                // own contents) and records that; the book's TEXT is never
                // copied out. The reader opens the ORIGINAL file in the same
                // engine, and TTS pulls a section's text when it needs one.
                try FileManager.default.copyItem(at: sourceURL, to: destination)
                do {
                    let result = try await DocumentParseService.probe(
                        fileExtension: docExt,
                        sourceURL: sourceURL
                    )
                    guard result.sectionCount > 0 else {
                        throw DocumentParseService.ParseError.malformed("the document has no readable chapters")
                    }
                    var hasCover = false
                    if let coverData = result.coverData {
                        try? coverData.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                        hasCover = true
                    }
                    // The engine's mobi getCover follows only the EXTH cover
                    // and thumbnail offsets; the native parser falls through
                    // to the first image record — the layer MOBI6 books keep
                    // their real cover in. Before the tile is synthesized for
                    // a cover-less mobi-family file, give the native parser
                    // one bounded look at the copied original.
                    if !hasCover,
                       let cover = Self.nativeDocumentCover(ext: docExt, fileURL: destination) {
                        try? cover.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                        hasCover = true
                    }
                    // The document's own title/author beat the filename when
                    // the format carries them (every family member does).
                    // A cover-less book gets the same synthesized shelf tile
                    // the EPUB path gives its office kin.
                    let fallback = (sourceURL.lastPathComponent as NSString).deletingPathExtension
                        .replacingOccurrences(of: "_", with: " ")
                    let title = result.title?.isEmpty == false ? result.title! : fallback
                    let author = result.author?.isEmpty == false ? result.author : nil
                    if !hasCover, let tile = Self.synthesizeDocCover(title: title, fileName: sourceURL.lastPathComponent) {
                        try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                        hasCover = true
                    }
                    // The spine: one entry per engine section ("chapter-0",
                    // … — the Linux spine's names, 0-based). No cover entry:
                    // the cover lives on the shelf (cover.jpg), and keeping
                    // the spine 1:1 with the engine's sections is what lets
                    // the reader's chapter bar, the TTS chain and the TOC
                    // share one index without offsets.
                    let spine = (0..<result.sectionCount).map { "chapter-\($0)" }
                    Log.shared.info(
                        "BooksStore: the foliate engine opened .\(docExt) — \(result.sectionCount) section(s), "
                            + "\(result.toc.count) toc row(s), cover \(hasCover ? "yes" : "none")"
                    )
                    documentImport = DocumentImportBits(
                        title: title, author: author,
                        spine: spine, toc: result.toc, hasCover: hasCover,
                        docRenderer: "foliate", docEngineTried: true
                    )
                } catch {
                    // The engine could not open this file (DRM, an exotic
                    // PDB that is really some other Palm format, a truncated
                    // download). The pre-foliate Swift parse is the fallback
                    // — same doc/ contract, the "pages" renderer — so the
                    // book still imports, speaks and renders exactly as it
                    // did before foliate existed. The refusal is remembered:
                    // the engine is not asked about this book again.
                    Log.shared.info(
                        "BooksStore: the foliate engine refused .\(docExt) (\(error.localizedDescription)) — falling back to the Swift parse"
                    )
                    do {
                        let sourceData = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
                        let result = try DocumentBook.parse(fileExtension: docExt, data: sourceData)
                        guard !result.chapters.isEmpty else {
                            throw DocumentParseError.malformed("the document has no readable chapters")
                        }
                        let docDir = dir.appendingPathComponent("doc", isDirectory: true)
                        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
                        for file in DocumentPages.files(
                            chapters: result.chapters, images: result.images, cover: result.cover
                        ) {
                            let target = docDir.appendingPathComponent(file.path)
                            try FileManager.default.createDirectory(
                                at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                            )
                            try file.data.write(to: target, options: .atomic)
                        }
                        var hasCover = false
                        if let coverData = result.cover?.data {
                            try? coverData.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                            hasCover = true
                        }
                        let meta = DocumentBook.metadata(fileExtension: docExt, data: sourceData)
                        let fallback = (sourceURL.lastPathComponent as NSString).deletingPathExtension
                            .replacingOccurrences(of: "_", with: " ")
                        let title = meta?.title?.isEmpty == false ? meta!.title! : fallback
                        let author = meta?.author?.isEmpty == false ? meta!.author : nil
                        if !hasCover, let tile = Self.synthesizeDocCover(title: title, fileName: sourceURL.lastPathComponent) {
                            try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                            hasCover = true
                        }
                        let spine = (result.cover != nil ? ["cover"] : [])
                            + (0..<result.chapters.count).map { "chapter-\($0)" }
                        let chapterOffset = result.cover != nil ? 1 : 0
                        let toc = result.chapters.enumerated().map { index, chapter -> BookTocEntry in
                            let label = chapter.title?.isEmpty == false
                                ? chapter.title!
                                : "Chapter \(index + 1)"
                            return BookTocEntry(
                                label: label,
                                href: "chapter-\(index)",
                                spineIndex: index + chapterOffset,
                                depth: chapter.tocDepth
                            )
                        }
                        Log.shared.info(
                            "BooksStore: parsed .\(docExt) natively — \(result.chapters.count) chapter(s), "
                                + "\(result.images.count) image(s), cover \(hasCover ? "yes" : "none")"
                        )
                        documentImport = DocumentImportBits(
                            title: title, author: author,
                            spine: spine, toc: toc, hasCover: hasCover,
                            docRenderer: "pages", docEngineTried: true
                        )
                    } catch {
                        importError = "Could not read the \(docExt.uppercased()) document: \(error.localizedDescription)"
                        try? FileManager.default.removeItem(at: dir)
                        return nil
                    }
                }
            } else if DocumentBook.canNormalize(ext) {
                // Normalize-to-EPUB: parse the document into chapters and emit
                // a real EPUB the reader + TTS pipeline already speak. One
                // dispatch for every format (DocumentBook) — the office set
                // (docx/doc/odt; the headless family above now goes native).
                // The parse carries the document's images and tables too:
                // images are packaged into the EPUB (rendered full-width by
                // the reader), tables become real bordered HTML tables, and
                // a cover (embedded thumbnail, the book's own art, or the
                // first image) rides along as the shelf cover.
                do {
                    // Read + parse OFF the main actor. A 50 MB `.azw3` spends
                    // real seconds decompressing, and this used to run inline
                    // on the main actor — the "the app freezes while importing
                    // a book" report.
                    let epub = try await Task.detached(priority: .userInitiated) { () -> Data in
                        let sourceData = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
                        let result = try DocumentBook.parse(fileExtension: ext, data: sourceData)
                        // The document's own title/author beat the filename when
                        // the format carries them (every new format does).
                        let meta = DocumentBook.metadata(fileExtension: ext, data: sourceData)
                        let fallback = (sourceURL.lastPathComponent as NSString).deletingPathExtension
                            .replacingOccurrences(of: "_", with: " ")
                        let title = meta?.title?.isEmpty == false ? meta!.title! : fallback
                        let author = meta?.author?.isEmpty == false ? meta!.author : nil
                        Log.shared.info(
                            "BooksStore: normalized .\(ext) — \(result.chapters.count) chapter(s), "
                            + "\(result.images.count) image(s), cover \(result.cover == nil ? "none" : "yes")"
                        )
                        return DocumentEpubConverter.epubData(
                            chapters: result.chapters,
                            title: title,
                            author: author,
                            images: result.images,
                            cover: result.cover
                        )
                    }.value
                    try epub.write(to: destination, options: .atomic)
                } catch {
                    importError = "Could not read the \(ext.uppercased()) document: \(error.localizedDescription)"
                    try? FileManager.default.removeItem(at: dir)
                    return nil
                }
            } else {
                try FileManager.default.copyItem(at: sourceURL, to: destination)
            }
        } catch {
            importError = "Could not copy \"\(sourceURL.lastPathComponent)\": \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: dir)
            return nil
        }

        let fileName = sourceURL.lastPathComponent
        var parsed = await Task.detached(priority: .userInitiated) { () -> Book in
            Self.buildManifest(id: id, format: format, originalFileName: fileName, directory: dir)
        }.value
        // A native document's parse already ran in the import task above —
        // its spine, TOC, cover stamp and own title/author land here, where
        // the EPUB path's equivalents come out of buildManifest's zip read.
        if let bits = documentImport {
            if let title = bits.title, !title.isEmpty { parsed.title = title }
            if let author = bits.author, !author.isEmpty { parsed.author = author }
            parsed.spine = bits.spine
            parsed.spineCount = bits.spine.isEmpty ? nil : bits.spine.count
            parsed.toc = bits.toc
            parsed.hasCover = bits.hasCover
            parsed.docRenderer = bits.docRenderer
            parsed.docEngineTried = bits.docEngineTried
            if bits.spine.isEmpty {
                parsed.importError = "The document has no readable chapters."
            }
        }
        // A deck's shelf picture is its OWN FIRST SLIDE — the same slide
        // the reader opens on, drawn by the same document the reader
        // draws, rasterized offscreen. A deck that cannot be rendered
        // keeps the synthesized tile (the same deliberate fallback every
        // other office import has).
        if case .slides = format {
            if let jpeg = await DeckThumbnailRenderer.firstSlideJPEG(
                bookDirectory: dir,
                format: format
            ) {
                try? jpeg.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                parsed.hasCover = true
                Self.markDeckThumbnail(id)
                Log.shared.info("BooksStore: deck «\(parsed.title)» — first slide rendered as the shelf picture")
            } else if Self.isOfficeDocument(fileName),
                      let tile = Self.synthesizeDocCover(title: parsed.title, fileName: fileName) {
                try? tile.write(to: dir.appendingPathComponent("cover.jpg"), options: .atomic)
                parsed.hasCover = true
                Log.shared.info("BooksStore: deck «\(parsed.title)» — the first slide could not be rendered, using the tile")
            }
        }

        do {
            let data = try JSONEncoder().encode(parsed)
            try data.write(to: Self.manifestURL(id), options: .atomic)
        } catch {
            importError = "Could not save book metadata: \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
        refresh()
        return parsed
    }

    /// What a native document import hands the manifest: the parse-derived
    /// spine (`chapter-N`, 1:1 with the foliate sections for a foliate
    /// import; the cover-first pages shape for a Swift-parse fallback), the
    /// TOC snapshot and the cover stamp, plus the document's own title/author
    /// and the renderer stamp the reader routes on.
    private struct DocumentImportBits {
        var title: String?
        var author: String?
        var spine: [String]
        var toc: [BookTocEntry]
        var hasCover: Bool
        var docRenderer: String
        /// The engine has had its try at this file (it opened it, or it
        /// refused it) — either way it is not asked again.
        var docEngineTried: Bool
    }

    /// Runs off-main. Reads only a few zip entries (epub) or the lazy
    /// PDFDocument attributes — never the whole book into memory.
    nonisolated private static func buildManifest(id: UUID, format: BookFormat, originalFileName: String, directory: URL) -> Book {
        let fallbackTitle = (originalFileName as NSString)
            .deletingPathExtension
            .replacingOccurrences(of: "_", with: " ")
        var book = Book(
            id: id,
            title: fallbackTitle,
            format: format,
            originalFileName: originalFileName
        )

        switch format {
        case .epub:
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("original.epub"), options: .mappedIfSafe) else {
                book.importError = "The EPUB file could not be read."
                return book
            }
            let info: EpubInfo
            do {
                info = try EpubParser.parse(archive: data)
            } catch let ZipReader.ZipError.encryptedEntry(name) {
                book.importError = "DRM-protected (encrypted \(name)) — can't be read aloud."
                return book
            } catch {
                book.importError = "This EPUB is malformed — chapters and speech may be unavailable."
                return book
            }
            book.title = info.title?.isEmpty == false ? info.title! : fallbackTitle
            book.author = info.creator?.isEmpty == false ? info.creator : nil
            book.spineCount = info.spine.isEmpty ? nil : info.spine.count
            // The TTS pipeline reads chapters straight from the archive with
            // these paths — no webview needed for speech.
            book.spine = info.spine.isEmpty ? nil : info.spine
            if let coverPath = info.coverPath,
               let coverData = try? ZipReader.readEntry(coverPath, in: data),
               !coverData.isEmpty {
                try? coverData.write(to: directory.appendingPathComponent("cover.jpg"), options: .atomic)
                book.hasCover = true
            }
            // Office-normalized books: when the document carried no embedded
            // thumbnail the generated EPUB has no cover at all — synthesize
            // a stylized tile (format-colored gradient + extension badge +
            // title) so the shelf shows something deliberate instead of the
            // plain format glyph.
            if !book.hasCover, Self.isOfficeDocument(originalFileName),
               let tile = Self.synthesizeDocCover(title: book.title, fileName: originalFileName) {
                try? tile.write(to: directory.appendingPathComponent("cover.jpg"), options: .atomic)
                book.hasCover = true
            }
            // Snapshot the TOC with spine indices so the reader can navigate
            // without a webview. Anchors whose href missed the spine are kept
            // but unlinked. depth rides along — the reader's drop-down TOC
            // tree reads it, and the reader already prefers this snapshot
            // over the webview's flat toc BECAUSE of it. The row's `#anchor`
            // rides along too: a row that names a SECTION opens that
            // section, not the top of its chapter.
            if !info.toc.isEmpty {
                book.toc = info.toc.map { entry in
                    BookTocEntry(label: entry.label, href: entry.href,
                                 spineIndex: entry.spineIndex, depth: entry.depth,
                                 fragment: entry.fragment)
                }
            }
            // The manifest is written by the current TOC parser.
            book.tocVersion = BooksStore.tocVersion
        case .pdf:
            // The copy is local, so PDFDocument(url:) stays lazy — no whole
            // PDF load just to read the title (ImportService's whole-doc
            // string extraction is the pattern we are deliberately avoiding).
            if let document = PDFDocument(url: directory.appendingPathComponent("original.pdf")) {
                if document.isLocked {
                    book.importError = "Password-protected PDF — can't be read aloud."
                    return book
                }
                book.pageCount = document.pageCount > 0 ? document.pageCount : nil
                // documentAttributes bridges as [AnyHashable: Any] — key it
                // with the full PDFDocumentAttribute spelling.
                let attrs = document.documentAttributes
                if let title = attrs?[PDFDocumentAttribute.titleAttribute] as? String, !title.isEmpty { book.title = title }
                if let author = attrs?[PDFDocumentAttribute.authorAttribute] as? String, !author.isEmpty { book.author = author }
                // Chapters = the PDF's own outline when it has one, heading
                // detection when it doesn't, labeled page ranges as the
                // floor. Resolved once here, stored in the manifest.
                let resolved = PdfText.resolveChapters(in: document)
                if !resolved.chapters.isEmpty {
                    book.pdfChapters = resolved.chapters
                    book.pdfChapterSource = resolved.source
                }
                // Scan verdict, stamped once: CamScanner's watermark has a
                // real text layer, so the manifest cannot assume "PDF = has
                // text". Playback re-tests each page anyway; this flag drives
                // the shelf row and the reader's force-OCR switch.
                let scan = PdfScanDetector.verdict(in: document)
                book.pdfIsScanned = scan.needsOCR
                Log.shared.info("BooksStore: scan probe «\(book.title)» — \(scan.reason)")
                // Cover = page 1 rendered to a JPEG (epubs carry their real
                // cover; without this PDFs show a generic glyph on the shelf).
                if let page = document.page(at: 0) {
                    if let data = Self.renderPDFCover(page: page) {
                        try? data.write(to: directory.appendingPathComponent("cover.jpg"), options: .atomic)
                        book.hasCover = true
                    }
                }
            }
        case .audio:
            book = Self.buildAudioManifest(book: book, directory: directory)
        case .document:
            // The parse already ran in the import task (it persisted doc/,
            // the cover and the parse's own metadata) — its spine, TOC and
            // cover stamp are merged into the book by the caller, so there
            // is nothing to re-read here. The original file stays whole.
            break
        case .slides(let ext):
            book = Self.buildSlidesManifest(book: book, extension: ext, directory: directory, fallbackTitle: fallbackTitle)
        }
        return book
    }

    /// A deck's manifest: the deck is parsed ONCE (SlideDeckKit) for its
    /// slide count, per-slide titles and its own metadata; the file itself
    /// stays untouched as `original.<ext>`. The spine entries ("slide-0",
    /// …) and one TOC row per slide are the exact shape the Linux app
    /// writes, so a deck imported here opens there and vice versa.
    nonisolated private static func buildSlidesManifest(book: Book, extension ext: String, directory: URL, fallbackTitle: String) -> Book {
        var book = book
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("original.\(ext)"), options: .mappedIfSafe) else {
            book.importError = "The \(ext.uppercased()) file could not be read."
            return book
        }
        let deck: SlideDeck
        do {
            deck = try DeckParser.parse(data)
        } catch SlideError.encrypted {
            book.importError = "This deck is password-protected — can't be read."
            return book
        } catch {
            book.importError = "This \(ext.uppercased()) could not be opened as a slide deck: \(error)"
            return book
        }
        guard !deck.slides.isEmpty else {
            book.importError = "The deck has no slides."
            return book
        }
        if !deck.title.isEmpty { book.title = deck.title }
        if !deck.author.isEmpty { book.author = deck.author }
        book.spineCount = deck.slides.count
        book.spine = (0..<deck.slides.count).map { "slide-\($0)" }
        book.toc = deck.slides.enumerated().map { index, slide in
            let label = slide.title.isEmpty ? "Slide \(index + 1)" : slide.title
            return BookTocEntry(label: label, href: "slide-\(index + 1)", spineIndex: index, depth: 0)
        }
        // A deck ships no cover image of its own — its shelf picture is its
        // OWN FIRST SLIDE, rasterized by the importer (DeckThumbnailRenderer)
        // once the manifest is built. The synthesized tile is only the
        // fallback for a deck that cannot be rendered.
        Log.shared.info(
            "BooksStore: imported deck «\(book.title)» — \(deck.slides.count) slide(s), "
                + "\(deck.media.count) image(s)"
        )
        return book
    }

    /// Bounded Ogg read: head for the identification header, tail for the
    /// last page's granule. nil for anything that is not an Ogg stream.
    nonisolated private static func oggSummary(url: URL) -> OggReader.Summary? {
        let size = Self.fileSize(of: url)
        guard size > Int64(Self.audioParseTailBytes),
              let head = Self.slice(of: url, from: 0, length: Self.audioParseHeadBytes),
              let tail = Self.slice(of: url, from: size - Int64(Self.audioParseTailBytes),
                                    length: Self.audioParseTailBytes)
        else { return nil }
        return try? OggReader.summary(head: head, tail: tail)
    }

    /// Chapter starts every 30 minutes, starting at 0 — long enough to be
    /// useful navigation, short enough that the contents list is not a
    /// hundred rows. A shorter book yields a single chapter (the caller's
    /// `count > 1` guard keeps the fallback out of the way).
    nonisolated private static func uniformChapterBoundaries(duration: Double) -> [Double] {
        let step: Double = 30 * 60
        guard duration > step else { return [0] }
        var out: [Double] = []
        var position = 0.0
        while position < duration - 60 { out.append(position); position += step }
        return out
    }

    /// Chapters through AVFoundation's own reader. `timeRange` carries each
    /// chapter's start AND duration, so ends are real, and the title comes
    /// from the group's metadata. Empty (not an error) when the file carries
    /// no chapter metadata AVFoundation understands.
    nonisolated private static func chaptersFromAVFoundation(_ asset: AVURLAsset, totalSeconds: Double) -> [AudioChapter] {
        // The sync accessor blocks until the metadata is loaded — exactly the
        // awaited semantics the metadata read below needs, on a thread that
        // may block (the detached manifest builder).
        let groups = asset.chapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)
        guard !groups.isEmpty else { return [] }
        var chapters: [AudioChapter] = []
        for group in groups {
            let start = group.timeRange.start.seconds
            let end = group.timeRange.end.seconds
            let title = group.items.first(where: { $0.commonKey == .commonKeyTitle })?.stringValue ?? ""
            guard start.isFinite, start >= 0, end.isFinite, end >= start else { continue }
            chapters.append(AudioChapter(title: title, startSeconds: start, endSeconds: end))
        }
        guard let normalized = AudiobookChapters.normalize(chapters, totalSeconds: totalSeconds), !normalized.isEmpty else {
            return []
        }
        return normalized
    }

    /// Reads what an audiobook file says about itself: title/author from the
    /// tags, duration from the audio file, and the chapter list from the
    /// container's own metadata. All off-main (the caller detaches) and all
    /// bounded — a chapter list is small by definition and the duration comes
    /// from AVURLAsset, which reads the header rather than the samples.
    nonisolated private static func buildAudioManifest(book: Book, directory: URL) -> Book {
        var book = book
        // Stamped HERE, not only by the backfill: this function IS the
        // reader, so a manifest it writes was built by the current rev. The
        // backfill's rev clause then only ever matches legacy manifests
        // (rev nil), instead of re-reading every freshly imported book once
        // just to acquire the stamp.
        book.audioReaderRev = Self.audioReaderRev
        let original = resolveAudioOriginalURL(book: book)

        // Ogg first: AVFoundation cannot parse the container at all, so every
        // AVURLAsset read below (duration, chapter groups, metadata) comes
        // back empty and the book used to import as a zero-length "Full
        // audiobook" with no tags. The container says all of it itself, and
        // the read is bounded — an 8 MB head for the `OpusHead` header, an
        // 8 MB tail for the final page's granule (the total sample count).
        // A 664 MB book is read in 16 MB.
        if Self.isOggContainer(original), let ogg = oggSummary(url: original) {
            // The container's own artwork (METADATA_BLOCK_PICTURE in the
            // OpusTags comments) is written the moment the summary hands it
            // over — this branch runs BEFORE the duration wait and the
            // metadata read below, which is exactly where a cover belongs:
            // it is the first thing the shelf tile asks for. AVFoundation
            // has no Ogg demuxer, so before rev 2 every Opus book's tile
            // stayed on the format glyph no matter what the file carried.
            if let artwork = ogg.artwork,
               Self.writeAudioCover(artwork, to: directory) {
                book.hasCover = true
            }
            if book.audioDuration == nil, ogg.duration > 0 {
                book.audioDuration = ogg.duration
            }
            // Chapter marks the container itself carries (OpusTags
            // CHAPTERxxx comments — what ffmpeg and m4b-tool write when a
            // chaptered book is re-encoded to Ogg) are the real thing; the
            // uniform division is the FALLBACK for streams with none. The
            // marks go through the same normalizer as the AVFoundation path
            // so duplicates or out-of-range marks cannot produce zero-length
            // or backwards chapters.
            if book.audioChapters == nil, ogg.duration > 0 {
                if ogg.chapters.count > 1 {
                    let raw = ogg.chapters.enumerated().map { index, chapter in
                        AudioChapter(
                            title: chapter.title,
                            startSeconds: chapter.startSeconds,
                            endSeconds: index + 1 < ogg.chapters.count
                                ? ogg.chapters[index + 1].startSeconds : ogg.duration
                        )
                    }
                    book.audioChapters = AudiobookChapters.normalize(raw, totalSeconds: ogg.duration)
                    book.audioChapterSource = "ogg-chapters"
                } else {
                    // No muxer's chapter table reached us — the reader gets
                    // the same uniform half-hour navigation it always did,
                    // and the contents list is still real navigation instead
                    // of one unskippable row. The count is logged because
                    // "chapters are still 30 minutes" is otherwise
                    // indistinguishable from "the file has no marks at all"
                    // and from "the parser missed them".
                    let boundaries = Self.uniformChapterBoundaries(duration: ogg.duration)
                    if boundaries.count > 1 {
                        book.audioChapters = boundaries.enumerated().map { index, start in
                            AudioChapter(
                                title: "Part \(index + 1)",
                                startSeconds: start,
                                endSeconds: index + 1 < boundaries.count
                                    ? boundaries[index + 1] : ogg.duration
                            )
                        }
                        book.audioChapterSource = "ogg-uniform"
                    }
                    Log.shared.info("AudioBook chapters: no OpusTags CHAPTER marks found in «\(book.title)» (\(ogg.chapters.count) parsed) — falling back to uniform half-hour division")
                }
            }
        }

        let asset = AVURLAsset(url: original, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

        // Tags + cover BEFORE the duration/chapter work. The metadata read
        // IS the cover's only source for M4B/MP3, and it used to run LAST —
        // after the 5 s-bounded duration wait and the whole chapter pass —
        // so the shelf tile sat on the format glyph through the longest
        // stretch of the import, the "artwork takes ages to show" report.
        // It is the cheapest read here (a header read, not a slice walk)
        // and the cover is the first thing the tile asks for, so it is
        // written the moment it is known.
        //
        // Tags: read the two common keys the shelf shows. `AVMetadataItem`
        // is created by asking the asset's metadata array for a key, not by
        // a static constructor — the asset loads its metadata lazily, so this
        // is a header read, not a whole-file scan.
        // Cover: MP4/M4B often embeds one. Without it the shelf shows the
        // format glyph, exactly as a cover-less PDF does.
        //
        // The metadata read must go through `load(.metadata)` FIRST on a
        // background thread: `asset.metadata` returns [] until the status
        // becomes .loaded, and the sync getter raced that load on device —
        // titles, authors AND covers all came back empty for files that
        // plainly had them (the "no thumbnail" report; the title survived
        // only because the filename fallback covered it).
        let metadataSem = DispatchSemaphore(value: 0)
        final class MetaBox { var value: [AVMetadataItem] = [] }
        let metaBox = MetaBox()
        Task.detached {
            if let items = try? await asset.load(.metadata) {
                metaBox.value = items
            }
            metadataSem.signal()
        }
        _ = metadataSem.wait(timeout: .now() + 5)
        let metadata = metaBox.value.isEmpty ? asset.metadata : metaBox.value

        let title = Self.metadataString(metadata, key: AVMetadataKey.commonKeyTitle.rawValue)
        if let title, !title.isEmpty { book.title = title }
        let artist = Self.metadataString(metadata, key: AVMetadataKey.commonKeyArtist.rawValue)
        if let artist, !artist.isEmpty { book.author = artist }
        if let artwork = Self.metadataData(metadata, key: AVMetadataKey.commonKeyArtwork.rawValue),
           !artwork.isEmpty,
           Self.writeAudioCover(artwork, to: directory) {
            book.hasCover = true
        }

        // Same awaited-load discipline as the metadata read above: the sync
        // `asset.duration` raced the async property load on device and could
        // come back 0 for files that play for hours (the last chapter then
        // ended at start+1s — one more contributor to "it stops after two
        // seconds").
        let durationSem = DispatchSemaphore(value: 0)
        final class Box { var value: CMTime = .invalid }
        let box = Box()
        Task.detached {
            if let duration = try? await asset.load(.duration) {
                box.value = duration
            }
            durationSem.signal()
        }
        _ = durationSem.wait(timeout: .now() + 5)
        let seconds = box.value.isValid ? box.value.seconds : asset.duration.seconds
        if seconds.isFinite, seconds > 0 { book.audioDuration = seconds }

        // Chapters, in order of trust:
        //   1. AVFoundation's own chapter reader — it understands chpl atoms
        //      AND QuickTime chapter tracks (the m4b-tool/ffmpeg form the
        //      hand parser needs a full sample-table walk for) and resolves
        //      titles. The first device round showed the byte parsers alone
        //      leave real books with "Full audiobook" as the only chapter.
        //   2. The hand parsers — the fallback for files AVFoundation opens
        //      without chapter metadata, and the unit-tested reference.
        //
        // Only an 8 MB head slice and (at most) one 8 MB tail slice are
        // read now — never the whole file. moov lives at the head
        // (+faststart) or the tail (plain ffmpeg) and nothing between is
        // a box header. Mapping a 266 MB m4b — let alone a 1.5 GB
        // Harrisons-sized one — to find a box that is at one end or the
        // other is the device freeze: every page of the map is a fault,
        // the utility queue competes with the main thread for I/O, and
        // taps stop landing.
        let avChapters = Self.chaptersFromAVFoundation(asset, totalSeconds: book.audioDuration ?? 0)
        if !avChapters.isEmpty {
            book.audioChapters = avChapters
            book.audioChapterSource = "avfoundation"
        }

        if book.audioChapters == nil {
            let chapters: [AudioChapter]
            if book.format == .audio, let head = Self.audioChapterHeadSlice(of: original) {
                if head.starts(with: [0x49, 0x44, 0x33]) {
                    // MP3: ID3v2 lives at the head, full stop.
                    chapters = AudiobookChapters.chaptersFromID3(head)
                } else {
                    // MP4-family: the HEAD slice starts on a box boundary
                    // so the normal box walk reads moov when the file was
                    // written +faststart. Otherwise moov lives at the end
                    // and the tail slice starts MID-mdat — no box walk
                    // works there, so chaptersFromMP4Tail hunts chpl by
                    // signature (its own count + title lengths validate
                    // the hit; a random 4CC in audio payload fails the
                    // parse and the scan moves on).
                    var found = AudiobookChapters.chaptersFromMP4(head, totalSeconds: book.audioDuration ?? 0)
                    if found.isEmpty {
                        let size = Self.fileSize(of: original)              // Int64
                        let tailStart = max(0, size - Int64(Self.audioParseTailBytes))
                        if let tail = Self.slice(of: original, from: tailStart, length: Self.audioParseTailBytes) {
                            found = AudiobookChapters.chaptersFromMP4Tail(tail, totalSeconds: book.audioDuration ?? 0)
                        }
                    }
                    chapters = found
                }
            } else {
                chapters = []
            }
            if !chapters.isEmpty {
                book.audioChapters = chapters
                book.audioChapterSource = "mp4-full"
            }
        }

        // No chapter metadata: the whole file is one chapter so the player bar
        // has a unit and the position can still be remembered. `single` is the
        // marker the shelf backfill looks for — a book that only ever got ONE
        // chapter may simply pre-date the readers above, so it is re-read once.
        if book.audioChapters == nil {
            book.audioChapters = [AudioChapter(
                title: "Full audiobook",
                startSeconds: 0,
                endSeconds: book.audioDuration ?? 0
            )]
            book.audioChapterSource = "single"
        }

        // One line that says what the file actually gave us — the device
        // round reports ("no thumbnail, no chapters") are unreadable without
        // knowing which of the three readers fired and what they found.
        Log.shared.info(
            "AudioBook import: «\(book.title)» \(String(format: "%.1f", book.audioDuration ?? -1))s, " +
            "\(book.audioChapters?.count ?? 0) chapter(s) via \(book.audioChapterSource ?? "?"), " +
            "cover \(book.hasCover ? "found" : "none"), author \(book.author ?? "-")"
        )
        return book
    }

    /// One common metadata key as a string, or nil. Tolerant by design: an
    /// unreadable or missing tag is not an import failure.
    nonisolated private static func metadataString(_ items: [AVMetadataItem], key: String) -> String? {
        guard let item = items.first(where: { $0.commonKey?.rawValue == key }) else { return nil }
        return item.stringValue
    }

    /// One common metadata key as data (the artwork path), or nil.
    nonisolated private static func metadataData(_ items: [AVMetadataItem], key: String) -> Data? {
        guard let item = items.first(where: { $0.commonKey?.rawValue == key }) else { return nil }
        return item.dataValue
    }

    /// Normalizes one embedded artwork payload into the shelf's cover.jpg.
    /// Re-encoded through UIImage on purpose: some covers arrive as PNG or
    /// odd-size HEIC payloads that a raw `.write` would store under a .jpg
    /// name the shelf's UIImage(data:) still decodes, but the FILES app and
    /// QuickLook reject. One normalized JPEG, always decodable. False when
    /// the payload does not decode — the tile keeps the format glyph rather
    /// than a file nothing can open.
    nonisolated private static func writeAudioCover(_ artwork: Data, to directory: URL) -> Bool {
        guard let image = UIImage(data: artwork),
              let jpeg = image.jpegData(compressionQuality: 0.85) else { return false }
        try? jpeg.write(to: directory.appendingPathComponent("cover.jpg"), options: [.atomic])
        return true
    }

    /// Renders one PDF page as a shelf-cover JPEG. Width-fixed (600 pt),
    /// height follows the page's own aspect ratio.
    nonisolated private static func renderPDFCover(page: PDFPage) -> Data? {
        let bounds = page.bounds(for: .cropBox)
        let width: CGFloat = 600
        let height = bounds.height > 0 ? width * bounds.height / bounds.width : width
        let thumbnail = page.thumbnail(of: CGSize(width: width, height: height), for: .cropBox)
        return thumbnail.jpegData(compressionQuality: 0.85)
    }

    // MARK: Document covers

    /// True when an originalFileName is one of the documents the import
    /// normalizes to EPUB — every one of them, not just the office set: a
    /// `.mobi`, `.fb2`, `.rtf`, `.htmlz` or `.txt` with no extractable cover
    /// gets the same synthesized tile (a real `.azw3` without a first image
    /// record is exactly as cover-less as a `.docx` without a thumbnail).
    nonisolated static func isOfficeDocument(_ fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return DocumentBook.canNormalize(ext)
    }

    /// The document cover when the ENGINE returned none: for the mobi
    /// family, the native parser's three-layer read (EXTH 201 → thumbnail →
    /// first image record — the engine follows only the two EXTH offsets)
    /// runs before the synthesized tile. nil for every other extension:
    /// those formats either produced their cover or have none to find, and
    /// the tile is the honest shelf state for them.
    nonisolated private static func nativeDocumentCover(ext: String, fileURL: URL) -> Data? {
        let lower = ext.lowercased()
        guard ["mobi", "azw", "azw3", "prc", "pdb"].contains(lower) else { return nil }
        // mappedIfSafe: no eager read — the parser touches three header
        // records and (rarely) one image record; the OS pages the rest out.
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return nil }
        return MobiParser.coverOnly(book: data)
    }

    /// A stylized shelf tile for office documents with no embedded
    /// thumbnail: a vertical gradient in the format's color, a large
    /// extension badge, and the document title wrapped underneath. Purely
    /// drawn shapes + text (no SF Symbols) so it renders identically off the
    /// main thread, where the detached manifest builder runs.
    nonisolated private static func synthesizeDocCover(title: String, fileName: String) -> Data? {
        let ext = (fileName as NSString).pathExtension.uppercased()
        let (topColor, bottomColor, badge): (UIColor, UIColor, String)
        switch ext {
        case "DOCX", "DOC":
            (topColor, bottomColor, badge) = (UIColor(red: 0.16, green: 0.36, blue: 0.68, alpha: 1),
                                              UIColor(red: 0.08, green: 0.20, blue: 0.44, alpha: 1), "DOC")
        case "PPTX", "ODP":
            (topColor, bottomColor, badge) = (UIColor(red: 0.86, green: 0.48, blue: 0.16, alpha: 1),
                                              UIColor(red: 0.62, green: 0.28, blue: 0.08, alpha: 1), "SLIDES")
        case "MOBI", "AZW", "AZW3", "PRC", "PDB":
            (topColor, bottomColor, badge) = (UIColor(red: 0.13, green: 0.45, blue: 0.42, alpha: 1),
                                              UIColor(red: 0.05, green: 0.26, blue: 0.30, alpha: 1), "EBOOK")
        case "FB2":
            (topColor, bottomColor, badge) = (UIColor(red: 0.48, green: 0.24, blue: 0.60, alpha: 1),
                                              UIColor(red: 0.28, green: 0.12, blue: 0.40, alpha: 1), "FB2")
        case "RTF":
            (topColor, bottomColor, badge) = (UIColor(red: 0.30, green: 0.34, blue: 0.40, alpha: 1),
                                              UIColor(red: 0.16, green: 0.19, blue: 0.24, alpha: 1), "RTF")
        case "HTML", "HTM", "HTMLZ":
            (topColor, bottomColor, badge) = (UIColor(red: 0.85, green: 0.36, blue: 0.28, alpha: 1),
                                              UIColor(red: 0.58, green: 0.18, blue: 0.16, alpha: 1), "WEB")
        default: // ODT and the plain-text/Markdown family
            (topColor, bottomColor, badge) = (UIColor(red: 0.36, green: 0.32, blue: 0.72, alpha: 1),
                                              UIColor(red: 0.22, green: 0.18, blue: 0.48, alpha: 1), "TEXT")
        }

        let size = CGSize(width: 600, height: 860)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [topColor.cgColor, bottomColor.cgColor] as CFArray,
                locations: [0, 1]
            )!
            context.cgContext.drawLinearGradient(
                gradient,
                start: .zero,
                end: CGPoint(x: 0, y: size.height),
                options: []
            )

            // Faint stacked-sheets motif behind the badge — enough texture
            // to read as a document without pretending to be the real cover.
            let sheetColor = UIColor.white.withAlphaComponent(0.10)
            for offset: CGFloat in [36, 24, 12] {
                let rect = CGRect(x: 150 + offset, y: 210 - offset, width: 300, height: 400)
                let path = UIBezierPath(roundedRect: rect, cornerRadius: 10)
                sheetColor.setFill()
                path.fill()
            }

            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 64, weight: .heavy),
                .foregroundColor: UIColor.white.withAlphaComponent(0.95),
            ]
            (badge as NSString).draw(
                at: CGPoint(x: 150, y: 350),
                withAttributes: badgeAttrs
            )

            // The title, wrapped over up to three lines under the badge.
            let titleStyle = NSMutableParagraphStyle()
            titleStyle.lineBreakMode = .byWordWrapping
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 34, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.92),
                .paragraphStyle: titleStyle,
            ]
            (title as NSString).draw(
                in: CGRect(x: 56, y: 600, width: size.width - 112, height: 170),
                withAttributes: titleAttrs
            )
        }
        return image.jpegData(compressionQuality: 0.85)
    }

    // MARK: - Mutations

    /// Soft-deletes into the recycle bin (notes' pattern): the file stays on
    /// disk for `Book.recycleRetentionDays`, so a mis-tap on a 3 GB
    /// audiobook is recoverable. purge() is the one real removal.
    func delete(_ book: Book) {
        guard let idx = allBooks.firstIndex(where: { $0.id == book.id }) else { return }
        var binned = book
        binned.deletedAt = Date()
        allBooks[idx] = binned
        books.removeAll { $0.id == book.id }
        save(binned)
        if book.format == .audio {
            NotificationCenter.default.post(name: .audioBookStopped, object: book.id)
        }
    }

    /// Moves a binned book back onto the shelf, timestamp preserved.
    func recover(_ book: Book) {
        guard let idx = allBooks.firstIndex(where: { $0.id == book.id }) else { return }
        var restored = book
        restored.deletedAt = nil
        allBooks[idx] = restored
        books = allBooks.filter { !$0.isDeleted }.sorted(by: Self.shelfOrder)
        save(restored)
    }

    /// Really deletes one binned book. No undo.
    func purge(_ book: Book) {
        try? FileManager.default.removeItem(at: Self.bookDirectory(book.id))
        allBooks.removeAll { $0.id == book.id }
        books.removeAll { $0.id == book.id }
    }

    /// Purges every binned book past the retention window — called on
    /// refresh (once per shelf open), like NotesStore's prune.
    private func pruneExpiredBooks() {
        let cutoff = Date().addingTimeInterval(-Double(Book.recycleRetentionDays) * 24 * 3600)
        let expired = allBooks.filter { ($0.deletedAt ?? .distantFuture) < cutoff }
        guard !expired.isEmpty else { return }
        for book in expired {
            try? FileManager.default.removeItem(at: Self.bookDirectory(book.id))
        }
        allBooks.removeAll { ($0.deletedAt ?? .distantFuture) < cutoff }
    }

    /// Really deletes every binned book.
    func emptyRecycleBin() {
        for book in allBooks where book.isDeleted {
            try? FileManager.default.removeItem(at: Self.bookDirectory(book.id))
        }
        allBooks.removeAll { $0.isDeleted }
    }

    /// Monotonic write counter per book — a detached encode-then-write can
    /// land AFTER a newer save (e.g. updatePosition fired again while the
    /// first encode was queued), and the stale manifest would win. Holding
    /// the newest sequence per book and dropping older writes at flush time
    /// keeps last-writer-wins instead of last-flush-wins (M18).
    private static let seqLock = NSLock()
    nonisolated(unsafe) private static var writeSeq: [UUID: Int] = [:]

    /// Saves a mutated book (position, lastOpenedAt) back to its manifest.
    /// Periodic position writes (AudioBookPlayer's 10 s ticker, the reader's
    /// scroll) call this often; save() re-derives nothing beyond the one
    /// book it's handed.
    ///
    /// `sync` is the scenePhase contract (same as NotesStore.flushNow): the
    /// process may be frozen the moment the caller returns, so a detached
    /// encode+write can never be trusted with it — the audiobook position
    /// was lost on background/kill exactly because every save, including the
    /// suspension flush, rode the detached path.
    func save(_ book: Book, sync: Bool = false) {
        guard let idx = allBooks.firstIndex(where: { $0.id == book.id }) else { return }
        allBooks[idx] = book
        if !book.isDeleted,
           let activeIdx = books.firstIndex(where: { $0.id == book.id }) {
            books[activeIdx] = book
        }
        Self.seqLock.lock()
        let seq = (Self.writeSeq[book.id] ?? 0) + 1
        Self.writeSeq[book.id] = seq
        Self.seqLock.unlock()
        let snapshot = book
        if sync {
            // A few KB of ONE book's JSON on the caller's thread — a write,
            // not a shelf re-encode. The seq bump above also retires any
            // in-flight detached save: its flush-time check sees a newer
            // sequence and drops the stale bytes.
            Self.writeManifest(snapshot: snapshot, seq: seq)
        } else {
            Task.detached(priority: .utility) {
                // Persist ONLY this book's manifest — the old path encoded the
                // whole shelf (books are structs carried in memory here, so a
                // position write paid for every other book's JSON on every 10 s
                // tick). One small atomic write per call instead.
                Self.writeManifest(snapshot: snapshot, seq: seq)
            }
        }
    }

    /// Encode + atomic write of ONE book's manifest, with the last-writer-
    /// wins check (M18) at flush time, not at issue time.
    nonisolated private static func writeManifest(snapshot: Book, seq: Int) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        // A NEWER save() was already issued while this encode was in
        // flight — drop the stale write rather than overwrite with it.
        seqLock.lock()
        let latest = writeSeq[snapshot.id]
        seqLock.unlock()
        guard latest == seq else { return }
        try? data.write(to: manifestURL(snapshot.id), options: .atomic)
    }

    func markOpened(_ book: Book) {
        var updated = liveEntry(for: book)
        updated.lastOpenedAt = Date()
        updated.deletedAt = nil      // opening a binned book un-bins it
        save(updated)
    }

    func updatePosition(_ book: Book, chapterIndex: Int, chapterFraction: Double, cfi: String? = nil, audioSeconds: Double? = nil, sync: Bool = false) {
        var updated = liveEntry(for: book)
        updated.position = BookPosition(
            chapterIndex: chapterIndex,
            chapterFraction: chapterFraction,
            cfi: cfi,
            audioSeconds: audioSeconds
        )
        save(updated, sync: sync)
    }

    /// Applies a field-level change to the book's CURRENT shelf entry.
    ///
    /// `save(_:)` REPLACES the whole entry, so a caller holding a stale
    /// snapshot would revert every field written since that snapshot was
    /// taken (the backfill's chapter list and scan flag, `lastOpenedAt`,
    /// the position). `mutate` merges instead: it starts from the live
    /// entry, applies the change, and writes that.
    ///
    /// Use `mutate` for every reader-side field change; use `save(_:)` only
    /// when the caller genuinely means to replace the entry (delete,
    /// recover, import).
    func mutate(_ book: Book, _ change: (inout Book) -> Void) {
        var updated = liveEntry(for: book)
        change(&updated)
        save(updated)
    }

    /// The book's CURRENT shelf entry — not the caller's snapshot.
    ///
    /// The readers hold the `Book` value they were constructed with, and
    /// that snapshot goes stale the moment anything else writes the
    /// manifest: the shelf backfill resolves `pdfChapters` / `pdfIsScanned`
    /// / the cover, `markOpened` stamps `lastOpenedAt`, the audio backfill
    /// rewrites the chapter table. A mutation built from the stale snapshot
    /// and written back with `save()` REPLACED the whole entry — silently
    /// reverting those newer fields.
    ///
    /// That is not a cosmetic loss. With the reader's `pdfChapters` reverted
    /// to an older list, the visible page no longer falls inside any
    /// chapter's page range, and the PDF reader's chapter lookup answered
    /// "the last chapter" — the exact report behind "next chapter only
    /// jumps to the last chapter". The same revert made the persisted
    /// position disagree with the page the reader was actually showing.
    ///
    /// Merging into the live entry keeps every field except the one the
    /// caller means to change.
    private func liveEntry(for book: Book) -> Book {
        allBooks.first(where: { $0.id == book.id }) ?? book
    }
}
