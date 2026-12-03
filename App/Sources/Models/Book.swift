import Foundation
import SpeechLogic

// BookFormat — the manifest's format enum, including the deck family — lives
// in the SpeechLogic package (Sources/SpeechLogic/BookFormat.swift): it is
// the cross-platform manifest contract, and its Linux round-trip ("pptx"
// decodes, re-encodes as "pptx") is pinned by BookFormatManifestTests.

/// Where the reader left off. EPUB: spine index + scroll fraction inside the
/// chapter; PDF: page index + fraction inside the page. One shape keeps the
/// manifest and the resume logic format-agnostic. `cfi` is EPUB-only and
/// survives font-size/rotation better than the index+fraction pair — when
/// set it wins on restore and the other fields are the fallback.
/// `audioSeconds` is audio-only: the absolute position in the FILE, written
/// whenever a real clock is available (every AVPlayer tick, and the Opus
/// engine path whose node clock is frame-exact). A Control-Center pause
/// resumes from this value instead of reconstructing seconds from a chapter
/// fraction, which is what lost 10–20 minutes on every resume (the 2026-10-13
/// report). Optional so manifests written before it keep decoding.
struct BookPosition: Codable, Equatable, Hashable {
    var chapterIndex: Int
    var chapterFraction: Double
    var cfi: String?
    var audioSeconds: Double?
}

/// One TOC row snapshotted at import time (epub: from EpubInfo's native
/// parse — the epub.js runtime TOC is the primary navigation, this is the
/// zero-webview fallback). PDF outlines are read live from PDFKit instead.
struct BookTocEntry: Codable, Equatable, Hashable {
    var label: String
    /// Zip entry path the entry points at (epub only).
    var href: String
    /// Index into the book's spine when it could be resolved.
    var spineIndex: Int?
    /// Nesting level for the drop-down TOC tree (0 = top). Optional so
    /// manifests written before round 6 keep decoding.
    var depth: Int?
    /// The `#anchor` inside the document the row names, when the row
    /// pointed at a SECTION rather than at the chapter's top. Optional, so
    /// manifests written before it keep decoding — and so the Linux app's
    /// manifest (which carries the same field) reads here unchanged.
    var fragment: String?
}

/// The library's manifest record — ONE manifest.json per book directory.
/// Deliberately not notes.json: a shelf of 50 MB books must not share the
/// file the editor rewrites on every save flush.
struct Book: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var title: String
    var author: String?
    var format: BookFormat
    var originalFileName: String
    var addedAt: Date
    var lastOpenedAt: Date?
    /// epub: chapter (spine) count.
    var spineCount: Int?
    /// epub: the spine's zip entry paths in reading order — the TTS chapter
    /// text pipeline reads chapters straight from the archive with these, no
    /// webview needed. Books imported before v1.4.2-P3 lack it; the Books
    /// store backfills lazily.
    var spine: [String]?
    /// pdf: page count.
    var pageCount: Int?
    /// pdf: speech chapters, resolved once at import (or lazily backfilled):
    /// the PDF's own outline tree when it has one, else heading detection,
    /// else labeled page ranges (`pdfChapterSource` records which). The TTS
    /// chapter pipeline reads these exactly like an epub's spine.
    var pdfChapters: [PdfChapter]?
    var pdfChapterSource: String?
    /// pdf: the user forced OCR for this book. Set when the automatic
    /// watermark test cannot recognize a scan (a producer variant the
    /// detector has no token for), so the reader would otherwise read the
    /// watermark aloud. Toggleable from the reader; persists per book.
    /// Non-optional with a default so manifests written before this existed
    /// keep decoding exactly as they did.
    var forceOCR: Bool = false
    /// pdf: the watermark-aware probe's answer, stamped once at import (or by
    /// the first backfill pass that saw it). nil = never probed — books
    /// written before the detector shipped. The shelf's "Scanned — OCR" row
    /// and the reader's force-OCR toggle both read it.
    var pdfIsScanned: Bool?
    /// audio: the chapters read out of the file's own metadata (chpl / ID3
    /// CHAP). One list, so the shelf, the player bar, lock screen and the
    /// mini-player all agree on the unit boundaries without re-parsing.
    var audioChapters: [AudioChapter]?
    /// audio: where the chapters came from — "chpl", "id3" or "single" when
    /// the file has no chapter metadata at all (one implicit chapter).
    var audioChapterSource: String?
    /// audio: the chapter-reader REVISION this manifest was last built with.
    /// nil = written before the counter existed (treated as 0). One re-read
    /// is needed after the adaptive-moov fix (rev 1): books imported under a
    /// reader that cut the head slice at 8 MB carried ZERO chapters for any
    /// faststart file whose moov exceeded it — stamped "single"/"-verified"
    /// and frozen by the terminal stamp, so the plain `-verified` gate alone
    /// would never repair them (the user's Dune: 16.3 MB moov, 55 missed
    /// chapters).
    var audioReaderRev: Int?
    /// audio: total duration in seconds, read at import for the player bar
    /// and the lock-screen scrubber.
    var audioDuration: Double?
    var hasCover: Bool
    var toc: [BookTocEntry]?
    /// The REVISION of the table-of-contents parser that wrote this book's
    /// manifest. 0 = written before the counter existed, or by the old
    /// parser (which dropped every container row and every section anchor).
    /// 2 = the stack parser: container rows survive, the rows are in the
    /// document's order, and every row carries its `#anchor` and its spine
    /// index.
    ///
    /// The counter is what lets an ALREADY-IMPORTED book be repaired: a
    /// manifest with a version below 2 is re-read once, on the next open,
    /// and written back with 2 — no re-import, no shelf-wide rescan. (The
    /// Linux app's rule, ported: `tocVersion` / `TOC_VERSION = 2`.)
    var tocVersion: Int = 0
    var position: BookPosition?
    /// Set at import when the book parsed badly (DRM/encryption, malformed
    /// container) — the shelf explains WHY instead of shelving a silent
    /// husk with no TOC and no TTS.
    var importError: String?
    /// Which engine renders a headless document (.mobi/.fb2/.rtf/…), stamped
    /// at import. "foliate" = the vendored foliate-js modules parse the book's
    /// ORIGINAL file in the reader webview (the Linux reader's pipeline — the
    /// import's TTS parse ran in the same engine, so the manifest's chapter
    /// indexes ARE the foliate section indexes). "pages" = the pre-foliate
    /// pipeline: the Swift-side parse persisted doc/ pages the scheme handler
    /// serves one per chapter. nil = written before the flag existed — every
    /// book that predates foliate renders "pages", exactly as it did.
    var docRenderer: String?
    /// Whether the foliate engine has had its try at this book. false for a
    /// book the engine has not been asked about yet (every book imported
    /// before the flag existed, and every fresh import until the engine
    /// reports back). true once the engine has answered: it opened the file
    /// (docRenderer "foliate") or it refused it (docRenderer "pages" — a
    /// DRM'd book, a .pdb that is really another Palm format). A refusal is
    /// terminal, so it is never asked again.
    var docEngineTried: Bool = false
    /// Soft-delete stamp for the books recycle bin — nil while the book is
    /// on the shelf. Optional so manifests written before the bin existed
    /// keep decoding exactly as they did.
    var deletedAt: Date?

    init(
        id: UUID,
        title: String,
        author: String? = nil,
        format: BookFormat,
        originalFileName: String,
        addedAt: Date = Date(),
        lastOpenedAt: Date? = nil,
        spineCount: Int? = nil,
        spine: [String]? = nil,
        pageCount: Int? = nil,
        pdfChapters: [PdfChapter]? = nil,
        pdfChapterSource: String? = nil,
        forceOCR: Bool = false,
        audioChapters: [AudioChapter]? = nil,
        audioChapterSource: String? = nil,
        audioDuration: Double? = nil,
        hasCover: Bool = false,
        toc: [BookTocEntry]? = nil,
        tocVersion: Int = 0,
        position: BookPosition? = nil,
        importError: String? = nil,
        deletedAt: Date? = nil,
        docRenderer: String? = nil,
        docEngineTried: Bool = false
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.format = format
        self.originalFileName = originalFileName
        self.addedAt = addedAt
        self.lastOpenedAt = lastOpenedAt
        self.spineCount = spineCount
        self.spine = spine
        self.pageCount = pageCount
        self.pdfChapters = pdfChapters
        self.pdfChapterSource = pdfChapterSource
        self.audioChapters = audioChapters
        self.audioChapterSource = audioChapterSource
        self.audioDuration = audioDuration
        self.hasCover = hasCover
        self.toc = toc
        self.tocVersion = tocVersion
        self.position = position
        self.importError = importError
        self.deletedAt = deletedAt
        self.docRenderer = docRenderer
        self.docEngineTried = docEngineTried
    }

    /// The document book renders through the foliate webview (the Linux
    /// reader's pipeline). Anything that predates the flag — or that fell
    /// back to the Swift-side parse at import — renders the persisted
    /// doc/ pages as before.
    var rendersWithFoliate: Bool {
        guard format.isDocument else { return false }
        return docRenderer == "foliate"
    }

    /// True when the book sits in the recycle bin.
    var isDeleted: Bool { deletedAt != nil }

    /// How long a binned book stays on disk. Same window as notes.
    static let recycleRetentionDays = 30

    // MARK: - Codable

    /// The manifest's keys — spelled out because the decoder below is
    /// hand-written.
    enum CodingKeys: String, CodingKey {
        case id, title, author, format, originalFileName, addedAt, lastOpenedAt
        case spineCount, spine, pageCount, pdfChapters, pdfChapterSource, forceOCR
        case pdfIsScanned, audioChapters, audioChapterSource, audioDuration
        case hasCover, toc, tocVersion, position, importError, docRenderer
        case docEngineTried, deletedAt
    }

    /// Decodes a manifest that was written by ANY version of the app.
    ///
    /// WHY this is hand-written: Swift's SYNTHESIZED decoder does not honour
    /// a property's default value — a `var flag: Bool = false` that is
    /// missing from the JSON makes the whole decode throw
    /// `keyNotFound`, and the shelf's loader skips a manifest it cannot
    /// decode (`try? … else { continue }`). So every field with a default
    /// (the OCR flag, the foliate-tried flag, the TOC version) was a
    /// landmine: a book imported before that field existed was not merely
    /// missing the flag, it was INVISIBLE — and, because the backfill that
    /// would have rewritten its manifest only ever sees books that decoded,
    /// it could never be repaired either.
    ///
    /// `decodeIfPresent … ?? default` is the rule here: a manifest written
    /// before a field existed decodes with that field's default, exactly as
    /// the comments on those fields always claimed.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.author = try container.decodeIfPresent(String.self, forKey: .author)
        self.format = try container.decode(BookFormat.self, forKey: .format)
        self.originalFileName = try container.decode(String.self, forKey: .originalFileName)
        self.addedAt = try container.decode(Date.self, forKey: .addedAt)
        self.lastOpenedAt = try container.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        self.spineCount = try container.decodeIfPresent(Int.self, forKey: .spineCount)
        self.spine = try container.decodeIfPresent([String].self, forKey: .spine)
        self.pageCount = try container.decodeIfPresent(Int.self, forKey: .pageCount)
        self.pdfChapters = try container.decodeIfPresent([PdfChapter].self, forKey: .pdfChapters)
        self.pdfChapterSource = try container.decodeIfPresent(String.self, forKey: .pdfChapterSource)
        self.forceOCR = try container.decodeIfPresent(Bool.self, forKey: .forceOCR) ?? false
        self.pdfIsScanned = try container.decodeIfPresent(Bool.self, forKey: .pdfIsScanned)
        self.audioChapters = try container.decodeIfPresent([AudioChapter].self, forKey: .audioChapters)
        self.audioChapterSource = try container.decodeIfPresent(String.self, forKey: .audioChapterSource)
        self.audioDuration = try container.decodeIfPresent(Double.self, forKey: .audioDuration)
        self.hasCover = try container.decodeIfPresent(Bool.self, forKey: .hasCover) ?? false
        self.toc = try container.decodeIfPresent([BookTocEntry].self, forKey: .toc)
        self.tocVersion = try container.decodeIfPresent(Int.self, forKey: .tocVersion) ?? 0
        self.position = try container.decodeIfPresent(BookPosition.self, forKey: .position)
        self.importError = try container.decodeIfPresent(String.self, forKey: .importError)
        self.docRenderer = try container.decodeIfPresent(String.self, forKey: .docRenderer)
        self.docEngineTried = try container.decodeIfPresent(Bool.self, forKey: .docEngineTried) ?? false
        self.deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}

extension Book {
    /// "Book Title — Chapter 3" style subtitle for the mini-player / list.
    var authorOrFormat: String {
        if let author, !author.isEmpty { return author }
        switch format {
        case .epub: return docKindLabel ?? "EPUB"
        case .document: return docKindLabel ?? format.fileExtension.uppercased()
        case .pdf: return "PDF"
        case .audio: return "Audiobook"
        case .slides(let ext): return Self.deckLabel(forExtension: ext) ?? ext.uppercased()
        }
    }

    /// The shelf label for a deck extension ("Slides" for pptx-family, "ODP").
    static func deckLabel(forExtension ext: String) -> String? {
        switch ext {
        case "pptx", "ppsx", "potx": return "Slides"
        case "odp": return "ODP"
        default: return nil
        }
    }

    /// What kind of document a shelf item really is, from the ORIGINAL file
    /// extension. Every DOCUMENT format either normalizes to EPUB at import
    /// (the office set) or renders natively as `.document` — the plain
    /// format read "EPUB" for a Word doc and for a Kindle book alike,
    /// except the deck family, which keeps its own file and says so. nil for
    /// genuine EPUBs.
    var docKindLabel: String? {
        if case .slides(let ext) = format {
            return Self.deckLabel(forExtension: ext)
        }
        guard format == .epub || format.isDocument else { return nil }
        switch (originalFileName as NSString).pathExtension.lowercased() {
        case "docx": return "Word"
        case "doc": return "Word 97"
        case "odt": return "ODT"
        case "mobi": return "Mobipocket"
        case "azw", "azw3": return "Kindle"
        case "prc": return "PalmDoc"
        case "fb2": return "FictionBook"
        case "rtf": return "RTF"
        case "html", "htm", "htmlz": return "Web page"
        case "txt", "text": return "Text"
        case "md", "markdown": return "Markdown"
        default: return nil
        }
    }
}
