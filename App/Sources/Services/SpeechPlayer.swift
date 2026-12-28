import Foundation
import UIKit
import AVFoundation
import SpeechLogic

/// UI-facing wrapper around the active speech engine. Engines are swappable at
/// runtime from Settings: Apple's system voice, or Kokoro once its model is
/// downloaded (with transparent fallback to system until then).
@MainActor
final class SpeechPlayer: ObservableObject {
    enum EngineKind: String, CaseIterable, Identifiable {
        // Declaration order = picker order (user-set). Kokoro is ONE engine
        // with a quality dial (2026-10-08 device feedback: two Kokoro rows
        // in the Engine picker + a separate "Kokoro quality" picker read as
        // three ways to say the same thing) — the compact/fp32 tier choice
        // lives in the quality section, and the picker rows below expose
        // only the engines that are genuinely different machines.
        case system
        case kokoro
        case nanoEdge
        case phonon
        case supertonic

        var id: String { rawValue }

        /// Engine name only — the picker renders `subtitle` underneath in
        /// the smaller secondary font. Marketing claims ("best quality",
        /// "fastest") are deliberately absent: they go stale as engines
        /// evolve, so rows state only verifiable facts (languages, voice
        /// counts, download sizes).
        var label: String {
            switch self {
            case .system: return "Apple system voice"
            case .kokoro: return "Kokoro"
            case .nanoEdge: return "Nano Edge"
            case .phonon: return "Phonon"
            case .supertonic: return "Supertonic"
            }
        }

        /// The factual detail line under the engine name (sizes, voices,
        /// languages) — everything the old picker/footer essays said without
        /// the "on-device neural" filler.
        var subtitle: String {
            switch self {
            case .system: return "Instant — no download"
            case .kokoro: return "28 English voices · ~341 MB, or ~92 MB compact"
            case .nanoEdge: return "Kokoro's 28 English voices, distilled · ~157 MB"
            case .phonon: return "English · 27 voices · ~192 MB"
            case .supertonic: return "Multilingual · 31 languages · 10 voice styles · ~399 MB"
            }
        }

        /// The stored-preference tier this engine kind resolves to when the
        /// Kokoro fp32 model is missing but the small one is present — and
        /// the tier the quality dial switches between. `kokoro` is the one
        /// kind; `kokoroSmall`/`kokoroOnnx` are TIERS the kind maps onto.
        var isKokoro: Bool { self == .kokoro }
    }

    @Published private(set) var state: SpeechState = .idle
    /// Speech progress 0…1 (chunk-granular) while speaking; nil otherwise.
    @Published private(set) var progress: Double?
    /// Speed preference. Persistence is debounced: the slider fires dozens of
    /// changes per drag and each one wrote UserDefaults; now one write lands
    /// 0.5 s after the drag settles.
    @Published var rateMultiplier: Double {
        didSet {
            guard rateMultiplier != oldValue else { return }
            // Live-apply: the engines read the rate per chunk, so the slider
            // takes effect from the next sentence without a restart (M14).
            engine?.speed = Float(min(2.0, max(0.5, rateMultiplier)))
            ratePersistTask?.cancel()
            ratePersistTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                UserDefaults.standard.set(self.rateMultiplier, forKey: "rateMultiplier")
            }
        }
    }
    private var ratePersistTask: Task<Void, Never>?
    @Published var engineKind: EngineKind {
        didSet {
            UserDefaults.standard.set(engineKind.rawValue, forKey: "engineKind")
            rebuildEngine()
        }
    }
    @Published var voice: String {
        didSet {
            UserDefaults.standard.set(voice, forKey: "voice")
            onnxEngine?.voice = voice
        }
    }
    /// Supertonic voice style ("M1"…"F5") and language (ISO code).
    @Published var supertonicVoice: String {
        didSet {
            UserDefaults.standard.set(supertonicVoice, forKey: "supertonicVoice")
            supertonicEngine?.voice = supertonicVoice
        }
    }
    /// Phonon voice id ("default" + the hub's en-us/en-gb voice_ids).
    @Published var phononVoice: String {
        didSet {
            UserDefaults.standard.set(phononVoice, forKey: "phononVoice")
            phononEngine?.voice = phononVoice
        }
    }
    /// Nano Edge voice code — one of ModelManager.nanoEdgeVoices, the same
    /// 28 English banks the Kokoro picker names (one voice code is one
    /// speaker in both engines; the preference stays per-engine so a
    /// Kokoro pick never silently re-speaks Nano Edge).
    @Published var nanoEdgeVoice: String {
        didSet {
            UserDefaults.standard.set(nanoEdgeVoice, forKey: "nanoEdgeVoice")
            nanoEngine?.voice = nanoEdgeVoice
        }
    }
    @Published var supertonicLang: String {
        didSet {
            UserDefaults.standard.set(supertonicLang, forKey: "supertonicLang")
            supertonicEngine?.lang = supertonicLang
        }
    }
    /// Identifier of the `AVSpeechSynthesisVoice` the system engine should
    /// use (Settings → System voice); nil = Apple's default en-US voice.
    /// Persisted, and forwarded to the engine so a change applies to the
    /// next utterance.
    @Published var systemVoiceIdentifier: String? {
        didSet {
            if let identifier = systemVoiceIdentifier {
                UserDefaults.standard.set(identifier, forKey: "systemVoiceIdentifier")
            } else {
                UserDefaults.standard.removeObject(forKey: "systemVoiceIdentifier")
            }
            systemEngine?.voiceIdentifier = systemVoiceIdentifier
        }
    }

    /// True when Kokoro is selected but its model isn't downloaded yet —
    /// the system engine is used in the meantime.
    private(set) var usingSystemFallback = false

    enum ExportState: Equatable {
        case idle
        case running(Double)
        case failed(String)
    }

    @Published private(set) var exportState: ExportState = .idle
    /// Set when a WAV export succeeds — the editor presents the share sheet
    /// and clears this when it dismisses.
    @Published var shareURL: URL?

    /// Title of the note currently being spoken (drives the mini-player).
    @Published private(set) var nowPlayingTitle: String?
    /// Identity of the note currently being spoken — mini-player taps
    /// navigate to it.
    @Published private(set) var nowPlayingNoteId: UUID?
    /// Books: id of the book being spoken (mini-player + reader suppression).
    @Published private(set) var nowPlayingBookId: String?
    /// Codename of the voice an in-picker audition is sampling, if any.
    @Published private(set) var auditioningVoice: String?

    // MARK: - Read-along (live sentence highlight)

    /// The exact text handed to the engine for the current playback (the
    /// note's speech text). ReadAlongView renders THIS string, so highlight
    /// coordinates can never drift — the v0.5 read-along failed partly by
    /// mapping engine ranges onto a differently-transformed editor text.
    @Published private(set) var activeSpeechText: String?
    /// UTF-16 range in `activeSpeechText` of the sentence currently sounding.
    @Published private(set) var readAlongRange: Range<Int>?
    /// Sentence-aligned pieces of activeSpeechText — UNPACKED one-piece-per-
    /// sentence spans from SentenceChunker.sentencePieces (chunks(for:) packs
    /// batches, which made the highlight cover whole batches of text).
    private var readAlongPieces: [(offset: Int, endOffset: Int)] = []
    /// UTF-16 offset of the trimmed string the engine received within
    /// activeSpeechText (engines trim; a resume adds the bookmark offset).
    private var engineSpeechOffset: Int = 0

    /// True while a read-along surface makes sense for the current playback.
    var readAlongActive: Bool {
        activeSpeechText != nil
            && (state == .speaking || state == .paused || state == .generating)
    }

    private func beginReadAlong(fullText: String, pieces: [(offset: Int, endOffset: Int)]? = nil) {
        activeSpeechText = fullText
        readAlongRange = nil
        readAlongPieces = []
        readAlongPiecesTask?.cancel()
        // Bump the generation on EVERY entry, including the pre-computed
        // fast path. It used to return before bumping, so a detached scan
        // started by an earlier call passed the guard below and later
        // overwrote the pieces with char-0-relative offsets — the
        // post-resume highlight desync.
        readAlongGeneration += 1
        // Pre-computed by snapResume — no scan needed (one pass instead of
        // three before the first phoneme on resume).
        if let pieces {
            readAlongPieces = pieces
            return
        }
        let generation = readAlongGeneration
        // A 200k-char chapter means a full sentence scan + ~1000 tuple
        // allocations — exactly at the chapter transition where the next
        // generation also kicks off. Compute off the main actor; the
        // highlight simply appears a beat later.
        readAlongPiecesTask = Task.detached(priority: .userInitiated) { [weak self] in
            let pieces = SentenceChunker.sentencePieces(in: fullText)
            await MainActor.run {
                guard let self,
                      self.readAlongGeneration == generation,
                      self.activeSpeechText == fullText else { return }
                self.readAlongPieces = pieces
            }
        }
    }

    private var readAlongPiecesTask: Task<Void, Never>?
    private var readAlongGeneration = 0

    private static func leadingWhitespaceUTF16(_ s: String) -> Int {
        var count = 0
        for ch in s {
            guard ch.isWhitespace else { break }
            count += String(ch).utf16.count
        }
        return count
    }

    private func updateReadAlong(engineCharsDone: Int) {
        guard activeSpeechText != nil, !readAlongPieces.isEmpty else { return }
        updateReadAlongRange(fullChar: engineSpeechOffset + engineCharsDone)
    }

    private func updateReadAlongRange(fullChar: Int) {
        // Publish ONLY when the sentence changes: the play-position
        // heartbeat fires ~3×/s and republishing every tick re-rendered the
        // read-along view constantly — the reported playback lag.
        let newRange: Range<Int>?
        if let piece = readAlongPieces.last(where: { fullChar >= $0.offset }) {
            newRange = piece.offset..<piece.endOffset
        } else if let first = readAlongPieces.first {
            newRange = first.offset..<first.endOffset
        } else {
            newRange = nil
        }
        if readAlongRange != newRange {
            readAlongRange = newRange
        }
    }

    private func endReadAlong() {
        readAlongPiecesTask?.cancel()
        readAlongGeneration += 1
        activeSpeechText = nil
        readAlongRange = nil
        readAlongPieces = []
    }
    /// Engine/voice to restore when the running audition finishes; nil once
    /// the user makes an explicit selection mid-audition.
    // The third slot carries whichever voice the ACTIVE engine kind uses at
    // audition time — supertonicVoice for .supertonic, phononVoice for
    // .phonon, the Kokoro voice is slot two.
    private var preAuditionState: (kind: EngineKind, voice: String, secondaryVoice: String)?

    // MARK: - Playback resume bookmark

    /// Publisher parameters for whatever is currently speaking. A book
    /// chapter sets the subtitle + cover; notes leave them nil so generic
    /// "Speechnotes" shows.
    struct NowPlayingPayload {
        var subtitle: String?
        var artworkPath: String?

        /// Decoded cover for `artworkPath`, cached because the lock-screen
        /// publish runs on every engine progress tick (~3.3 Hz during
        /// playback). The old call site decoded the JPEG in the publish
        /// call's ARGUMENT LIST — the throttle in NowPlayingCenter drops the
        /// write but cannot drop a decode that already happened to build the
        /// arguments (audit R18). Re-decoded only when the path changes.
        var artworkImage: UIImage?

        init(subtitle: String? = nil, artworkPath: String? = nil, artworkImage: UIImage? = nil) {
            self.subtitle = subtitle
            self.artworkPath = artworkPath
            self.artworkImage = artworkImage
        }

        /// Decode on demand; the result is stored back so the next tick reuses
        /// the same UIImage. Main-thread only — every caller is.
        mutating func resolvedArtwork() -> UIImage? {
            guard let artworkPath else { return nil }
            if artworkImage == nil {
                artworkImage = UIImage(contentsOfFile: artworkPath)
            }
            return artworkImage
        }

        mutating func invalidateArtwork() {
            artworkImage = nil
        }
    }
    var nowPlayingPayload = NowPlayingPayload()

    struct PlaybackBookmark: Codable {
        // Notes carry noteId; books carry bookId + chapterIndex instead.
        // Optional + tolerant decode so older payloads (noteId-only) and
        // note payloads (no book fields) both keep decoding.
        var noteId: UUID?
        var bookId: String?
        var chapterIndex: Int?
        let charsDone: Int
        let textLength: Int
        let textHash: Int64
        let savedAt: Date

        init(
            noteId: UUID? = nil,
            bookId: String? = nil,
            chapterIndex: Int? = nil,
            charsDone: Int,
            textLength: Int,
            textHash: Int64,
            savedAt: Date
        ) {
            self.noteId = noteId
            self.bookId = bookId
            self.chapterIndex = chapterIndex
            self.charsDone = charsDone
            self.textLength = textLength
            self.textHash = textHash
            self.savedAt = savedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            noteId = try c.decodeIfPresent(UUID.self, forKey: .noteId)
            bookId = try c.decodeIfPresent(String.self, forKey: .bookId)
            chapterIndex = try c.decodeIfPresent(Int.self, forKey: .chapterIndex)
            charsDone = try c.decode(Int.self, forKey: .charsDone)
            textLength = try c.decode(Int.self, forKey: .textLength)
            textHash = try c.decode(Int64.self, forKey: .textHash)
            savedAt = try c.decode(Date.self, forKey: .savedAt)
        }
    }

    /// Per-item bookmark persistence (Documents/bookmarks.json, one slot
    /// per note / book-chapter, legacy single slot migrated on first read).
    private let bookmarkStore = BookmarkStore.shared

    /// Key of the item the in-flight bookmark belongs to — the BookmarkStore
    /// slot written on every tick. Replaces the old single UserDefaults slot
    /// (which let book B destroy note A's resume position).
    private var inFlightBookmark: PlaybackBookmark?
    private var inFlightBookmarkKey: String?
    /// Raw engine progress of the CURRENT speak call (0…1 over the text that
    /// was actually passed to the engine, which on a resume is the suffix).
    private var lastRawProgress: Double = 0
    /// Fraction of the full text already spoken when this speak call is a
    /// resume; published progress is remapped through this.
    private var resumeBaseFraction: Double = 0

    /// Stable (process-independent) hash — String.hashValue is seeded per
    /// launch and would invalidate bookmarks across restarts. Implementation
    /// lives in SpeechLogic (TextHash) so CI tests pin it.
    nonisolated static func stableHash(_ s: String) -> Int64 {
        TextHash.stableHash(s)
    }

    /// UTF-16 offset of the last sentence boundary at-or-before charsDone —
    /// resume re-speaks the interrupted sentence from its start. Delegates to
    /// SentenceChunker so the rules match the chunking the engines use
    /// (whitespace-after-`.` requirement, decimal guard, CJK terminators,
    /// all line-break variants) instead of a looser byte scan.
    nonisolated static func resumeOffset(in text: String, charsDone: Int) -> Int {
        guard charsDone > 0 else { return -1 }
        return SentenceChunker.resumeOffset(in: text, charsDone: charsDone)
    }

    /// Loads the stored bookmark if it's for this note, this exact text,
    /// recent (<30 days), and at a meaningful position.
    private func resumePlan(for noteId: UUID, fullText: String) -> (offset: Int, suffix: String, pieces: [(offset: Int, endOffset: Int)])? {
        guard let mark = bookmarkStore.get(BookmarkStore.noteKey(noteId)) else { return nil }
        let length = fullText.utf16.count
        guard mark.noteId == noteId,
              mark.textLength == length,
              mark.textHash == Self.stableHash(fullText),
              Date().timeIntervalSince(mark.savedAt) < 30 * 24 * 3600,
              mark.charsDone >= 40,
              mark.charsDone < length
        else { return nil }
        return Self.snapResume(mark: mark, fullText: fullText)
    }

    /// Book variant: the bookmark must match this book AND chapter.
    private func resumeBookPlan(bookId: String, chapterIndex: Int, fullText: String) -> (offset: Int, suffix: String, pieces: [(offset: Int, endOffset: Int)])? {
        guard let mark = bookmarkStore.get(BookmarkStore.bookKey(bookId, chapter: chapterIndex)) else { return nil }
        let length = fullText.utf16.count
        guard mark.bookId == bookId,
              mark.chapterIndex == chapterIndex,
              mark.textLength == length,
              mark.textHash == Self.stableHash(fullText),
              Date().timeIntervalSince(mark.savedAt) < 30 * 24 * 3600,
              mark.charsDone >= 40,
              mark.charsDone < length
        else { return nil }
        return Self.snapResume(mark: mark, fullText: fullText)
    }

    /// Shared resume math: snap to a sentence boundary and return the suffix
    /// the engine should speak PLUS the precomputed sentence pieces for that
    /// suffix. On resume the engine re-chunks the suffix and beginReadAlong
    /// re-scans pieces — three full-text passes before the first phoneme.
    /// Pre-computing pieces here (the boundary is already known) collapses
    /// that to one pass.
    private static func snapResume(mark: PlaybackBookmark, fullText: String) -> (offset: Int, suffix: String, pieces: [(offset: Int, endOffset: Int)])? {
        let length = fullText.utf16.count
        let offset = Self.resumeOffset(in: fullText, charsDone: mark.charsDone)
        guard offset > 0, offset < length else { return nil }
        let units = Array(fullText.utf16)
        let suffix = String(decoding: Array(units[offset...]), as: UTF16.self)
        guard !suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let pieces = SentenceChunker.sentencePieces(in: suffix)
            .map { (offset: $0.offset + offset, endOffset: $0.endOffset + offset) }
        return (offset, suffix, pieces)
    }

    /// True when the editor should show "Restart from beginning".
    func hasResumeOption(for noteId: UUID, text: String) -> Bool {
        resumePlan(for: noteId, fullText: text) != nil
    }

    /// Call on background/suspension — wired into SpeechnotesApp's
    /// scenePhase hook.
    func persistPlaybackBookmark() {
        guard let mark = inFlightBookmark, let key = inFlightBookmarkKey else { return }
        bookmarkStore.set(key, mark)
        bookmarkStore.persistNow()
    }

    private func clearBookmark() {
        if let key = inFlightBookmarkKey {
            bookmarkStore.remove(key)
        }
        inFlightBookmark = nil
        inFlightBookmarkKey = nil
    }

    /// Set by SpeechnotesApp so the player can resolve a saved bookmark's
    /// note id back to its current text without importing the store.
    var notesProvider: ((UUID) -> Note?)?
    /// Called when the app returns to the foreground from a REAL backgrounding
    /// (the caller gates on that — see SpeechnotesApp's wasBackgrounded).
    /// Three jobs, in order:
    ///
    /// 1. **Re-assert a live session.** Backgrounding can leave a session
    ///    configured but inactive (an interruption that fired while the app
    ///    was away, a route change). Reactivating is free and is what makes
    ///    the difference between "paused" and "suspended".
    /// 2. **Repair the wedge.** A state that claims speech with no live
    ///    engine session behind it is silent dead air the mini-player still
    ///    advertises — the exact state that gets the process suspended.
    ///    Unlike `abandonLiveSession`, the bookmark is KEPT: the position
    ///    is real, only the pipeline is dead.
    /// 3. **Auto-resume a recent bookmark** — notes and now BOOKS too. A
    ///    book the system suspended mid-listen used to come back silent
    ///    with the reader claiming speech; it now picks up where it was.
    ///    The 30-minute window is deliberate: anything older is stale
    ///    context the user did not ask to have replayed.
    func reconcileOnForeground() {
        if state != .idle {
            if let engine, engine.hasLiveSession {
                AudioSessionSetup.activate(prefix: "SpeechPlayer")
            } else {
                Log.shared.error("SpeechPlayer: foreground reconcile — state \(state) with no live session; keeping the bookmark, abandoning the pipeline")
                onNaturalFinish = nil
                persistPlaybackBookmark()
                engine?.stop()
                state = .idle
                endPlaybackGraceIfNeeded()
                lastRawProgress = 0
                resumeBaseFraction = 0
                nowPlayingTitle = nil
                nowPlayingNoteId = nil
                nowPlayingBookId = nil
                finishAuditionIfActive()
                endReadAlong()
                NowPlayingCenter.shared.clear()
            }
        }
        resumeMostRecentBookmark()
    }

    /// Replay the most recent bookmark (half an hour back) — the widget's
    /// Resume, and the tail of a foreground reconcile. A no-op while
    /// playback is live, mid-audition, or a book chain is armed: the
    /// chain's advance Task survives a suspension and continues on resume,
    /// and during the between-chapters gap `state` is .idle with the chain
    /// armed — auto-resuming would hijack the chain into replaying an
    /// older chapter.
    func resumeMostRecentBookmark(within seconds: TimeInterval = 30 * 60) {
        guard state == .idle, auditioningVoice == nil else { return }
        guard onNaturalFinish == nil else { return }
        guard let (key, mark) = bookmarkStore.mostRecentBookmark(within: seconds) else { return }
        if let noteId = mark.noteId, let note = notesProvider?(noteId) {
            Log.shared.info("SpeechPlayer: resuming bookmarked note after suspension")
            // Speak the same derived text every other path speaks. The stored
            // bookmark's textHash is over the speech text, so replaying raw
            // note.text here could never match it (with rendering on) — the
            // resume would silently fall through to "from the beginning" and
            // then prime the slot with the raw-text hash, corrupting the
            // bookmark for the editor's next tap. Key name shared with
            // NoteEditorView's @AppStorage("renderMarkdown").
            let renderMarkdown = UserDefaults.standard.bool(forKey: "renderMarkdown")
            let speechText = SpeechText.forNote(note, renderMarkdown: renderMarkdown)
            togglePlay(speechText, note: note)
        } else if let bookId = mark.bookId, let chapterIndex = mark.chapterIndex {
            // The handler is wired in SpeechnotesApp's onAppear, where the
            // BooksStore is in scope to resolve the id back to a Book.
            Log.shared.info("SpeechPlayer: resuming bookmarked book after suspension (ch\(chapterIndex))")
            bookResumeHandler?(bookId, chapterIndex)
        } else {
            // The note was deleted (or the bookmark predates book keys) —
            // drop the slot so we stop seeing it.
            bookmarkStore.remove(key)
        }
    }

    /// Set by SpeechnotesApp so a foreground reconcile can hand a book
    /// bookmark to BookPlaybackController with the BooksStore in scope.
    var bookResumeHandler: ((String, Int) -> Void)?

    private func recordWidgetRecents(note: Note?, book: BookPlaybackRef?) {
        if let book {
            WidgetRecents.record(kind: "book", id: book.id, title: book.title, chapterIndex: book.chapterIndex)
        } else if let note {
            WidgetRecents.record(kind: "note", id: note.id.uuidString, title: note.title)
        }
    }

    // MARK: - Widget transport (speechnotes://player)

    /// The Quick Controls widget's transport commands — the semantics the
    /// lock-screen remote already uses, without a remote command object.
    /// `toggle` when idle resumes the most recent bookmark instead of
    /// nothing: a widget has no context to say WHICH item it wants, and the
    /// bookmark is the best answer the app has.
    func widgetTransport(_ command: String) {
        switch command {
        case "toggle":
            if state == .idle { resumeMostRecentBookmark() } else { togglePlay("") }
        case "stop":
            stop()
        case "back":
            // Book: the controller's chapter chain owns the skip. Note:
            // sentence step. Same split the remote handler makes.
            if nowPlayingBookId != nil { onChapterSkip?(-1) } else { stepSpeechSentence(-1) }
        case "forward":
            if nowPlayingBookId != nil { onChapterSkip?(1) } else { stepSpeechSentence(1) }
        default:
            break
        }
    }

    /// Sentence rewind/forward for the note being spoken — the same math
    /// PlayerControlsBar's step buttons run: the anchor is the sounding
    /// sentence's start, so mashing steps one sentence per press. The
    /// respeak goes through playFrom, which snaps, primes the bookmark and
    /// keeps the read-along in sync.
    private func stepSpeechSentence(_ delta: Int) {
        guard delta == -1 || delta == 1 else { return }
        guard let range = readAlongRange,
              let full = activeSpeechText, !full.isEmpty else { return }
        let pieces = SentenceChunker.sentencePieces(in: full)
        guard !pieces.isEmpty else { return }
        let index: Int?
        if delta == 1 {
            // First piece that STARTS after the current piece's start.
            index = pieces.firstIndex { $0.offset > range.lowerBound }
        } else {
            index = pieces.lastIndex { $0.offset < range.lowerBound }
        }
        guard let index else { return }
        // The live item keeps its identity through the respeak.
        let note = nowPlayingNoteId.flatMap { notesProvider?($0) }
        playFrom(full, at: pieces[index].offset, note: note)
    }

    /// Stop + speak the full text from the start, clearing any bookmark.
    func restartFromBeginning(_ text: String, note: Note?) {
        playFrom(text, at: 0, note: note)
    }

    /// Speak `text` starting at a UTF-16 offset (the 2026-10-13
    /// start-from-point work). The offset is SNAPPED to the sentence
    /// boundary at-or-before it — the same resume math bookmarks use — so
    /// playback always starts on a sentence, never mid-word, and the
    /// read-along + bookmark math inherits the same suffix machinery a
    /// suspension-resume uses.
    ///
    /// Offset 0 is the plain restartFromBeginning path. The start point
    /// becomes the new bookmark (charsDone: offset) exactly like a resume,
    /// so an interruption five seconds later still resumes from HERE, not
    /// from the top.
    ///
    /// SUPERSEDES IN PLACE — deliberately NO stop() call. The engines'
    /// speak() contract already supersedes a live session (SystemEngine
    /// bumps the epoch and drops stale didCancels; the streaming core bumps
    /// the generation and floods the pacing gate). Going through stop()
    /// here published an ASYNC .idle callback that landed AFTER this new
    /// session had started — same engine instance, so the identity guard
    /// passed — and its idle branch then wiped the brand-new read-along
    /// state (activeSpeechText = nil → the read-along surface collapsed to
    /// markdown preview) and churned nowPlayingNoteId → nil (→ the editor's
    /// suppression flipped off → a second mini-player stacked under the
    /// editor's own bar). The 2026-10-15 device report, both symptoms.
    func playFrom(_ text: String, at offset: Int, note: Note? = nil, book: BookPlaybackRef? = nil) {
        ensureNowPlayingWired()
        claimPlaybackOwnership("play from point")
        // A note taking over ends book auto-advance and the book's
        // lock-screen dressing (togglePlay's rule); a book play-from-point
        // keeps the chain armed so the chapter still auto-advances.
        if book == nil {
            onNaturalFinish = nil
            nowPlayingPayload = NowPlayingPayload()
        }
        nowPlayingTitle = note?.title ?? book?.title
        nowPlayingNoteId = note?.id
        nowPlayingBookId = book?.id
        recordWidgetRecents(note: note, book: book)

        guard offset > 0 else {
            clearBookmark()
            resumeBaseFraction = 0
            lastRawProgress = 0
            beginReadAlong(fullText: text)
            engineSpeechOffset = Self.leadingWhitespaceUTF16(text)
            if let note { primeBookmark(noteId: note.id, fullText: text) }
            if let book { primeBookBookmark(bookId: book.id, chapterIndex: book.chapterIndex, fullText: text) }
            engine?.speak(text, rateMultiplier: rateMultiplier)
            return
        }
        // Snap to the sentence boundary at-or-before the offset, then
        // speak the suffix — identical to a bookmark resume, which is what
        // makes read-along, progress remapping and the bookmark itself all
        // correct for a mid-text start.
        guard let plan = Self.snapResume(
            mark: PlaybackBookmark(
                noteId: note?.id,
                bookId: book?.id,
                chapterIndex: book?.chapterIndex,
                charsDone: offset,
                textLength: text.utf16.count,
                textHash: Self.stableHash(text),
                savedAt: Date()
            ),
            fullText: text
        ) else {
            // The offset sat past the last sentence boundary (or the text
            // has none past it) — nothing to speak from there; fall back to
            // a clean restart rather than silently doing nothing.
            playFrom(text, at: 0, note: note, book: book)
            return
        }
        clearBookmark()
        resumeBaseFraction = Double(plan.offset) / Double(max(1, text.utf16.count))
        lastRawProgress = 0
        beginReadAlong(fullText: text, pieces: plan.pieces)
        engineSpeechOffset = plan.offset + Self.leadingWhitespaceUTF16(plan.suffix)
        if let note {
            primeBookmark(noteId: note.id, fullText: text, charsDone: plan.offset)
        } else if let book {
            primeBookBookmark(bookId: book.id, chapterIndex: book.chapterIndex, fullText: text, charsDone: plan.offset)
        }
        Log.shared.info("SpeechPlayer: playing from char \(plan.offset)/\(text.utf16.count)")
        engine?.speak(plan.suffix, rateMultiplier: rateMultiplier)
    }

    private func primeBookmark(noteId: UUID, fullText: String, charsDone: Int = 0) {
        let key = BookmarkStore.noteKey(noteId)
        inFlightBookmarkKey = key
        inFlightBookmark = PlaybackBookmark(
            noteId: noteId,
            charsDone: charsDone,
            textLength: fullText.utf16.count,
            textHash: Self.stableHash(fullText),
            savedAt: Date()
        )
        bookmarkStore.set(key, inFlightBookmark!)
    }

    private func primeBookBookmark(bookId: String, chapterIndex: Int, fullText: String, charsDone: Int = 0) {
        let key = BookmarkStore.bookKey(bookId, chapter: chapterIndex)
        inFlightBookmarkKey = key
        inFlightBookmark = PlaybackBookmark(
            bookId: bookId,
            chapterIndex: chapterIndex,
            charsDone: charsDone,
            textLength: fullText.utf16.count,
            textHash: Self.stableHash(fullText),
            savedAt: Date()
        )
        bookmarkStore.set(key, inFlightBookmark!)
    }

    /// Raw engine progress maps back to absolute chars: on a resume the
    /// engine only ever saw the suffix. Written through to the item's own
    /// slot (BookmarkStore coalesces the disk write).
    private func updateBookmarkChars(rawProgress: Double) {
        guard let mark = inFlightBookmark else { return }
        let base = resumeBaseFraction * Double(mark.textLength)
        let suffixLength = max(1, Double(mark.textLength) - base)
        let chars = min(mark.textLength - 1, Int(base + rawProgress * suffixLength))
        inFlightBookmark = PlaybackBookmark(
            noteId: mark.noteId,
            bookId: mark.bookId,
            chapterIndex: mark.chapterIndex,
            charsDone: chars,
            textLength: mark.textLength,
            textHash: mark.textHash,
            savedAt: Date()
        )
        if let key = inFlightBookmarkKey {
            bookmarkStore.set(key, inFlightBookmark!)
        }
    }

    /// True while an audition sample is sounding.
    var isAuditioning: Bool { auditioningVoice != nil }
    /// Set by the note editor while IT shows its full PlayerControlsBar for
    /// the same note that is speaking — the global mini-player then yields
    /// so two control bars never stack at the bottom of the screen.
    @Published var miniPlayerSuppressed = false
    /// Mini-player tap while a BOOK speaks: the book to jump to. The overlay
    /// posts the tab-switch notification AND stores the id here, because the
    /// notification can fire before the Books tab has installed its listener;
    /// BooksView consumes the slot in onAppear. Plain var — no publication
    /// needed, the consumer reads it once.
    var pendingBookJumpId: String?
    /// The compact player bar is shown while real speech is active (never
    /// for picker auditions, and never while the editor's own controls for
    /// the same note are on screen).
    var showMiniPlayer: Bool {
        (state == .speaking || state == .paused || state == .generating)
            && !isAuditioning && !miniPlayerSuppressed
    }

    /// Friendly description of the voice the active engine will use.
    var currentVoiceDescription: String {
        switch engineKind {
        case .system:
            return "Apple voice"
        case .kokoro:
            return usingSystemFallback
                ? "Apple voice (model missing)"
                : VoiceCatalog.subtitle(for: voice, kind: .kokoro)
        case .nanoEdge:
            return usingSystemFallback
                ? "Apple voice (model missing)"
                : VoiceCatalog.subtitle(for: nanoEdgeVoice, kind: .nanoEdge)
        case .phonon:
            return usingSystemFallback
                ? "Apple voice (model missing)"
                : VoiceCatalog.subtitle(for: phononVoice, kind: .phonon)
        case .supertonic:
            return usingSystemFallback
                ? "Apple voice (model missing)"
                : VoiceCatalog.subtitle(for: supertonicVoice, kind: .supertonic)
        }
    }

    private var engine: (any SpeechEngine)?
    private var onnxEngine: OnnxKokoroEngine?
    private var supertonicEngine: SupertonicEngine?
    private var phononEngine: PhononEngine?
    private var nanoEngine: NanoEdgeEngine?
    private var systemEngine: SystemEngine?

    init() {
        let defaults = UserDefaults.standard
        rateMultiplier = defaults.object(forKey: "rateMultiplier") as? Double ?? 1.0
        // v1.7.4 merged the two Kokoro picker rows into ONE engine with a
        // quality dial, so the preference becomes `kokoro` + a separate
        // tier flag. Older stored values all carry over:
        //  - "kokoroOnnx" (v1.5–1.7.3 fp32) and the v0.6–v0.7 "kokoro"
        //    (removed Metal engine) → Kokoro at High;
        //  - "kokoroSmall"/"kitten" (the compact tier, both spellings) →
        //    Kokoro at Compact;
        //  - "soprano" (removed v1.7.1) → Kokoro at High, voice cleared.
        let storedEngine = defaults.string(forKey: "engineKind")
        let carriedKind: EngineKind
        if storedEngine == "kokoro" || storedEngine == "kokoroOnnx" || storedEngine == "soprano" {
            carriedKind = .kokoro
            if storedEngine == "soprano", defaults.string(forKey: "voice") == "soprano" {
                defaults.set("am_eric", forKey: "voice")
            }
        } else if storedEngine == "kokoroSmall" || storedEngine == "kitten" {
            carriedKind = .kokoro
            // Value first, key second — this line had them swapped, so the
            // migrated tier never landed and compact users opened on High.
            defaults.set("compact", forKey: "kokoroTier")
            defaults.removeObject(forKey: "kittenVoice")
            defaults.removeObject(forKey: "recentKittenVoices")
        } else {
            carriedKind = EngineKind(rawValue: storedEngine ?? "") ?? .system
        }
        if storedEngine != nil, storedEngine != carriedKind.rawValue {
            defaults.set(carriedKind.rawValue, forKey: "engineKind")
        }
        engineKind = carriedKind
        voice = defaults.string(forKey: "voice") ?? "am_eric"
        supertonicVoice = defaults.string(forKey: "supertonicVoice") ?? "M1"
        supertonicLang = defaults.string(forKey: "supertonicLang") ?? "en"
        phononVoice = defaults.string(forKey: "phononVoice") ?? "default"
        // The Linux catalog's default voice for nano-edge-tts.
        nanoEdgeVoice = defaults.string(forKey: "nanoEdgeVoice") ?? "af_heart"
        systemVoiceIdentifier = defaults.string(forKey: "systemVoiceIdentifier")
    }

    /// Called once the view hierarchy is live — doing this in `init` risks
    /// the LiveContainer crash the HANDOVER doc bisected: read/writing
    /// StateObjects from an App-level init forces model creation before any
    /// scene exists.
    private var playbackWired = false
    func wirePlaybackOnce() {
        guard !playbackWired else { return }
        playbackWired = true

        rebuildEngine()

        ModelManager.shared.onReady = { [weak self] in
            self?.rebuildEngine()
        }
        // A soft-deleted or purged note must not keep talking — the mini
        // player would otherwise narrate something that no longer exists.
        NotificationCenter.default.addObserver(
            forName: .noteDeleted,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let deletedId = notification.object as? UUID else { return }
            // Its saved playback slot goes with the note (the bin's
            // purge paths never reach clearBookmark).
            BookmarkStore.shared.removeAll(forNote: deletedId)
            guard self.nowPlayingNoteId == deletedId else { return }
            Log.shared.info("SpeechPlayer: deleted note was playing — stopping")
            self.stop()
        }
        // Headphones unplugged / Bluetooth headset died → iOS switches the
        // route to the speaker mid-sentence. Standard audio-app behavior is
        // to PAUSE, not to start blaring from the speaker. One observer here
        // covers every engine.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            if reasonRaw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
               self.state == .speaking {
                Log.shared.info("SpeechPlayer: audio route lost — pausing")
                self.engine?.pause()
            }
        }
        Log.shared.info("SpeechPlayer wired (engine=\(engineKind.rawValue), voice=\(voice), supertonic=\(supertonicVoice)@\(supertonicLang))")
    }

    /// Lock screen / Control Center / headset buttons are wired lazily on
    /// the FIRST real playback, never at launch — registering
    /// MPRemoteCommandCenter during app startup is a LiveContainer crash
    /// hazard (the host app owns the remote-command registry).
    private var nowPlayingWired = false
    private func ensureNowPlayingWired() {
        guard !nowPlayingWired else { return }
        nowPlayingWired = true

        NowPlayingCenter.shared.configure()
        // Chapter skip is off until a book binds — leaves notes with greyed
        // track buttons instead of the system default (no-op taps).
        NowPlayingCenter.shared.setChapterSkipEnabled(false)
        // The handler must report whether the TTS side CONSUMED the command:
        // NowPlayingCenter turns a false into a command failure for iOS, so
        // the lock screen stops believing taps "worked" against a session
        // that cannot act on them. NowPlayingCenter dispatches on the main
        // thread and this class is main-actor — the synchronous Bool return
        // is sound; no async hop may sit between the decision and the answer.
        NowPlayingCenter.shared.onCommand = { [weak self] command in
            guard let self else { return false }
            return self.consumeRemoteCommand(command)
        }
    }

    /// The TTS half of the remote-command router. True = this player acted
    /// on the command; false = it could not (wrong state, nothing live), so
    /// the command falls through / reports failure rather than being
    /// silently swallowed.
    private func consumeRemoteCommand(_ command: NowPlayingCenter.Command) -> Bool {
        switch command {
        case .play:
            guard state == .paused else { return false }
            claimPlaybackOwnership("remote play")
            engine?.resume()
            return true
        case .pause:
            guard state == .speaking else { return false }
            engine?.pause()
            return true
        case .toggle:
            switch state {
            case .speaking:
                engine?.pause()
                return true
            case .paused:
                claimPlaybackOwnership("remote toggle")
                engine?.resume()
                return true
            default:
                return false
            }
        case .stop:
            guard state != .idle else { return false }
            stop()
            return true
        case .previousChapter:
            // Chapter-gone-back is a book-level op — the player forwards to
            // BookPlaybackController, which owns the chapter chain. A no-op
            // for notes, and reported as such.
            guard nowPlayingBookId != nil else { return false }
            onChapterSkip?(-1)
            return true
        case .nextChapter:
            guard nowPlayingBookId != nil else { return false }
            onChapterSkip?(1)
            return true
        case .skipBackward, .skipForward:
            // ±N-second seeking exists only for audiobooks; the skip
            // commands never reach this handler (they don't fall through
            // the router). Listed for exhaustiveness.
            return false
        }
    }

    var activeEngineName: String {
        engine?.name ?? "none"
    }

    /// Unloads the ~399 MB Supertonic session set after 5 minutes idle:
    /// in LiveContainer every guest shares the jetsam budget, so a merely
    /// SELECTED engine shouldn't pin it for hours. The engine transparently
    /// reloads (and logs) on next use.
    private var supertonicIdleUnloadTask: Task<Void, Never>?
    private func scheduleSupertonicIdleUnload() {
        supertonicIdleUnloadTask?.cancel()
        guard engineKind == .supertonic, supertonicEngine != nil else { return }
        supertonicIdleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.engineKind == .supertonic, self.state == .idle, !self.isExporting else { return }
            guard self.supertonicEngine?.hasLoadedModel == true else { return }
            Log.shared.info("SpeechPlayer: unloading idle Supertonic sessions (~399 MB)")
            self.supertonicEngine = nil
            self.rebuildEngine()
        }
    }

    /// Same idle-unload contract for the Kokoro session (fp32 ~326 MB of
    /// resident weights, compact int8 ~92 MB). Supertonic already had one; the
    /// Kokoro instance was pinned for the whole session once the user
    /// switched off it, and in LiveContainer the jetsam budget is shared
    /// across guests. Reload-on-next-use is transparent (and logged) —
    /// the fp32 model has to re-parse at first play, which is why the
    /// TTL-cached validation still lets the cold load land in the
    /// model-ready metric instead of the play-path validation one.
    private var kokoroIdleUnloadTask: Task<Void, Never>?
    private func scheduleKokoroIdleUnload() {
        kokoroIdleUnloadTask?.cancel()
        guard engineKind == .kokoro, onnxEngine != nil else { return }
        kokoroIdleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.engineKind == .kokoro else { return }
            guard self.state == .idle, !self.isExporting else { return }
            guard self.onnxEngine?.hasLoadedModel == true else { return }
            Log.shared.info("SpeechPlayer: unloading idle Kokoro sessions")
            let keepVoice = self.voice
            self.onnxEngine = nil
            self.onnxEngineFileIsBig = self.kokoroWantsBigModel
            self.rebuildEngine()
            self.onnxEngine?.voice = keepVoice
        }
    }

    /// Phonon joins the same single-slot idle-unload group: two fp32 ORT
    /// sessions (~166 MB of weights) stay resident after the user switches
    /// away, same jetsam arithmetic as Supertonic/Kokoro. Reload-on-next-use
    /// is transparent (and logged).
    private var phononIdleUnloadTask: Task<Void, Never>?
    private func schedulePhononIdleUnload() {
        phononIdleUnloadTask?.cancel()
        guard engineKind == .phonon, phononEngine != nil else { return }
        phononIdleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.engineKind == .phonon else { return }
            guard self.state == .idle, !self.isExporting else { return }
            guard self.phononEngine?.hasLoadedModel == true else { return }
            Log.shared.info("SpeechPlayer: unloading idle Phonon sessions")
            let keepVoice = self.phononVoice
            self.phononEngine = nil
            self.rebuildEngine()
            self.phononEngine?.voice = keepVoice
        }
    }

    /// Nano Edge joins the same single-slot idle-unload group: two fp32 ORT
    /// sessions (~142 MB of graph weights) stay resident after the user
    /// switches away. Reload-on-next-use is transparent (and logged).
    private var nanoIdleUnloadTask: Task<Void, Never>?
    private func scheduleNanoIdleUnload() {
        nanoIdleUnloadTask?.cancel()
        guard engineKind == .nanoEdge, nanoEngine != nil else { return }
        nanoIdleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.engineKind == .nanoEdge else { return }
            guard self.state == .idle, !self.isExporting else { return }
            guard self.nanoEngine?.hasLoadedModel == true else { return }
            Log.shared.info("SpeechPlayer: unloading idle Nano Edge sessions")
            let keepVoice = self.nanoEdgeVoice
            self.nanoEngine = nil
            self.rebuildEngine()
            self.nanoEngine?.voice = keepVoice
        }
    }

    /// Which model file the cached OnnxKokoroEngine instance points at —
    /// the fp32 and compact tiers share one slot, so a tier switch must
    /// rebuild it rather than reuse the other tier's session.
    private var onnxEngineFileIsBig = true

    /// The user's Kokoro tier choice: true = fp32 (High), false = compact
    /// (Compact). A Compact choice whose model is missing falls back to
    /// fp32 at build time (`rebuildEngine` decides from what is actually
    /// downloaded) — the dial is the INTENT, the build is the reality.
    var kokoroWantsBigModel: Bool {
        UserDefaults.standard.string(forKey: "kokoroTier") != "compact"
    }

    private func rebuildOnnxEngine(big: Bool) {
        if onnxEngine == nil || onnxEngineFileIsBig != big {
            // The tier tag is derived from the file INSIDE the engine (Batch
            // A3) and is deliberately not passed here, so the two call sites
            // cannot disagree about what they built.
            let onnx = big
                ? OnnxKokoroEngine(
                    modelFileURL: ModelManager.onnxModelFileURL,
                    modelFilesValid: { ModelManager.onnxFilesAreValid() }
                )
                : OnnxKokoroEngine(
                    modelFileURL: ModelManager.smallModelFileURL,
                    modelFilesValid: { ModelManager.smallFilesAreValid() }
                )
            onnx.voice = voice
            onnxEngine = onnx
            onnxEngineFileIsBig = big
        } else {
            onnxEngine?.voice = voice
        }
    }

    /// Ends a live session WITHOUT leaving the player wedged.
    ///
    /// The engine callbacks install an identity guard (`activeEngine ===
    /// self.engine`) so a stale engine can't clobber live state. That guard
    /// is right for stale engines and wrong for the CURRENT one being torn
    /// down: its `.idle` publish is exactly the transition the player must
    /// observe. So this method does the state reset itself — the same block
    /// the callbacks run on `.idle` — and then stops the engine, which
    /// publishes into a guard that now harmlessly fails.
    ///
    /// An abandoned session is a deliberate end, like an explicit stop: the
    /// bookmark is cleared, NOT persisted, so the abandoned position never
    /// auto-resumes on the next foreground (the user chose to leave it).
    ///
    /// `preservingBookmark: true` is the TAKEOVER variant: the in-flight
    /// mark is written to its slot (not removed), so the item being
    /// abandoned stays resumable exactly where the listener left it —
    /// "note A paused → open note B → play B" must leave A resumable. Same
    /// cleanup path either way; only the bookmark's fate differs.
    private func abandonLiveSession(reason: String, preservingBookmark: Bool = false) {
        guard state != .idle else { return }
        Log.shared.info("SpeechPlayer: abandoning live session (\(reason)\(preservingBookmark ? ", bookmark preserved" : ""))")
        onNaturalFinish = nil
        if preservingBookmark {
            persistPlaybackBookmark()
        } else {
            clearBookmark()
        }
        engine?.stop()
        state = .idle
        endPlaybackGraceIfNeeded()
        lastRawProgress = 0
        resumeBaseFraction = 0
        nowPlayingTitle = nil
        nowPlayingNoteId = nil
        nowPlayingBookId = nil
        finishAuditionIfActive()
        endReadAlong()
        NowPlayingCenter.shared.clear()
        NowPlayingCenter.shared.setChapterSkipEnabled(false)
    }

    /// Self-heal: a state that claims speech while no engine has a live
    /// session is the wedge (a past rebuild path, a stale callback). The
    /// engines know whether they are actually running, so ask them before
    /// trusting our own state. Called at the top of togglePlay.
    private func healStuckStateIfNeeded() {
        guard state != .idle else { return }
        if let engine, engine.hasLiveSession { return }
        Log.shared.error("SpeechPlayer: state was \(state) with no live session — resetting to idle")
        abandonLiveSession(reason: "self-heal")
    }

    /// Re-drives the engine build after a Kokoro TIER change (the quality
    /// dial) — the same rebuild a kind switch performs, public because the
    /// settings view owns the dial. A tier change mid-session abandons the
    /// live session exactly like an engine switch: the fp32 and compact
    /// graphs are different sessions and audio cannot continue across them.
    func rebuildKokoroTier() {
        guard engineKind == .kokoro else { return }
        rebuildEngine()
    }

    /// Re-drives the engine build after the Supertonic CoreML EP flag
    /// changes (Phase 5 experiment dial, settings-owned). Same semantics as
    /// rebuildKokoroTier: a variant change mid-session abandons the live
    /// session exactly like an engine switch, because the CPU and EP
    /// sessions are different ORT graphs. The rebuild itself reconciles the
    /// warm engine's variant with the flag (the supertonic branch below
    /// keeps a same-kind engine warm — the EP check is what forces the
    /// rebuild).
    func rebuildSupertonicEngineVariant() {
        guard engineKind == .supertonic else { return }
        rebuildEngine()
    }

    private func rebuildEngine() {
        // A live session belongs to the OLD engine. Stopping it makes that
        // core publish .idle — but its onStateChanged closure fails the
        // identity guard below (self.engine has already moved on), so
        // SpeechPlayer.state would stay stuck at .speaking/.generating with
        // nothing playing: the mini-player never hides, read-along never
        // ends, and every later play tap lands on `case .speaking` and pauses
        // the engine that never started. The user-reported wedge.
        //
        // Fix: tear the session down deliberately, THROUGH the same path the
        // engine callbacks use, BEFORE the engine pointer moves.
        abandonLiveSession(reason: "engine switch")

        scheduleSupertonicIdleUnload()
        scheduleKokoroIdleUnload()
        schedulePhononIdleUnload()
        scheduleNanoIdleUnload()

        // The Supertonic set is ~399 MB of resident sessions — release it as
        // soon as another engine takes over (single-slot rule, PocketPal
        // lesson). The other engines' sessions are an order of magnitude
        // smaller and stay warm for instant switching — EXCEPT Kokoro's:
        // an fp32 ORT session is ~326 MB, and Supertonic + Kokoro resident
        // together is exactly the background-persistence jetsam arithmetic
        // (phys_footprint vs the ceiling, see the memory vitals). The mirror
        // of the Supertonic release, for the same reason: only the system
        // engine is cheap enough to keep warm. (scheduleKokoroIdleUnload
        // above only covers the STAYING-on-Kokoro case; its guard returns
        // early on a switch-away, which is how the session used to stay
        // resident here.) Phonon (~166 MB of fp32 flow+decoder weights)
        // joins the same release-on-switch rule.
        if engineKind != .supertonic {
            supertonicEngine = nil
        }
        if engineKind != .kokoro {
            onnxEngine = nil
            onnxEngineFileIsBig = true
        }
        if engineKind != .phonon {
            phononEngine = nil
        }
        if engineKind != .nanoEdge {
            nanoEngine = nil
        }
        if engineKind == .supertonic, ModelManager.shared.supertonicIsReady {
            // The warm-engine guard reconciles the VARIANT too: a same-kind
            // rebuild (flag flip) must not keep the old-variant session set.
            // Default OFF — the CPU engine is the shipped baseline; the Core
            // ML EP engine (Phase 5) is an explicit settings opt-in.
            let wantsCoreML = UserDefaults.standard.bool(forKey: "supertonicUseCoreML")
            if supertonicEngine == nil || supertonicEngine?.usesCoreMLEP != wantsCoreML {
                supertonicEngine = nil
                let supertonic = SupertonicEngine(usesCoreMLEP: wantsCoreML)
                supertonic.voice = supertonicVoice
                supertonic.lang = supertonicLang
                supertonicEngine = supertonic
            }
            engine = supertonicEngine
            usingSystemFallback = false
            Log.shared.info("SpeechPlayer: engine → Supertonic (\(supertonicVoice), \(supertonicLang))")
        } else if engineKind == .phonon {
            if ModelManager.shared.phononIsReady {
                if phononEngine == nil {
                    let phonon = PhononEngine()
                    phonon.voice = phononVoice
                    phononEngine = phonon
                }
                engine = phononEngine
                usingSystemFallback = false
                Log.shared.info("SpeechPlayer: engine → Phonon (\(phononVoice))")
            } else {
                if systemEngine == nil {
                    systemEngine = SystemEngine()
                }
                systemEngine?.voiceIdentifier = systemVoiceIdentifier
                engine = systemEngine
                usingSystemFallback = true
                Log.shared.info("SpeechPlayer: Phonon selected but model missing — system voice in use")
            }
        } else if engineKind == .nanoEdge {
            if ModelManager.shared.nanoIsReady {
                if nanoEngine == nil {
                    let nano = NanoEdgeEngine()
                    nano.voice = nanoEdgeVoice
                    nanoEngine = nano
                }
                engine = nanoEngine
                usingSystemFallback = false
                Log.shared.info("SpeechPlayer: engine → Nano Edge (\(nanoEdgeVoice))")
            } else {
                if systemEngine == nil {
                    systemEngine = SystemEngine()
                }
                systemEngine?.voiceIdentifier = systemVoiceIdentifier
                engine = systemEngine
                usingSystemFallback = true
                Log.shared.info("SpeechPlayer: Nano Edge selected but model missing — system voice in use")
            }
        } else if engineKind == .kokoro {
            // The tier the DIAL asks for, falling back to whichever Kokoro
            // model is actually present — Compact with only fp32 downloaded
            // plays fp32, and vice versa; the pick is logged either way.
            let wantsBig = kokoroWantsBigModel
            let big = wantsBig
                ? (ModelManager.shared.isReady || !ModelManager.shared.smallIsReady)
                : (ModelManager.shared.smallIsReady || !ModelManager.shared.isReady)
            let bigReady = big ? ModelManager.shared.isReady : ModelManager.shared.smallIsReady
            if bigReady {
                rebuildOnnxEngine(big: big)
                engine = onnxEngine
                usingSystemFallback = false
                Log.shared.info("SpeechPlayer: engine → Kokoro \(big ? "fp32" : "compact") (\(voice))")
            } else {
                // Neither model present — the system fallback.
                if systemEngine == nil {
                    systemEngine = SystemEngine()
                }
                systemEngine?.voiceIdentifier = systemVoiceIdentifier
                engine = systemEngine
                usingSystemFallback = true
                Log.shared.info("SpeechPlayer: neural engine selected but model missing — system voice in use")
            }
        } else {
            if systemEngine == nil {
                systemEngine = SystemEngine()
            }
            systemEngine?.voiceIdentifier = systemVoiceIdentifier
            engine = systemEngine
            usingSystemFallback = engineKind == .supertonic || engineKind == .phonon
            if usingSystemFallback {
                Log.shared.info("SpeechPlayer: neural engine selected but model missing — system voice in use")
            }
        }

        // Capture the engine instance so a callback arriving from the OLD
        // engine after a rebuildEngine() swap doesn't clobber live state.
        let activeEngine = engine

        activeEngine?.onStateChanged = { [weak self] newState in
            Task { @MainActor in
                guard let self,
                      let activeEngine = activeEngine,
                      activeEngine === self.engine else { return }
                self.state = newState
                if newState == .idle {
                    // The grace window exists for live speech only — idle in
                    // every form (note finish, chapter finish, stop, abandon)
                    // hands it back BEFORE the book-chain guard below, since a
                    // book's between-chapters idle is exactly when the
                    // chapter-gap grace takes over.
                    self.endPlaybackGraceIfNeeded()
                    // BOOK completion is handled ENTIRELY by onFinished
                    // (which fires before this idle transition): it advances
                    // the chapter, re-publishes the lock screen, and clears
                    // the bookmark. This branch must NOT run for a book —
                    // clearing nowPlayingTitle here would wipe the next
                    // chapter's title that onNaturalFinish just set.
                    self.endPlaybackGraceIfNeeded()
                    guard self.onNaturalFinish == nil else { return }
                    if self.lastRawProgress >= 0.98 {
                        self.clearBookmark()
                    } else if self.inFlightBookmark != nil {
                        self.persistPlaybackBookmark()
                    }
                    self.lastRawProgress = 0
                    self.resumeBaseFraction = 0
                    self.nowPlayingTitle = nil
                    self.nowPlayingNoteId = nil
                    self.nowPlayingBookId = nil
                    self.finishAuditionIfActive()
                    self.endReadAlong()
                    NowPlayingCenter.shared.clear()
                } else {
                    // Grace-window housekeeping per transition, then the
                    // lock-screen publish — which must run for EVERY non-idle
                    // state (the old single else was the publish's home; the
                    // branches below must not swallow it).
                    if newState == .paused {
                        // Paused audio holds no background assertion worth the
                        // window: hand the grace back so a parked session does
                        // not pin background time. A backgrounded resume
                        // re-arms via the .speaking/.generating case below.
                        self.endPlaybackGraceIfNeeded()
                    } else if newState == .speaking || newState == .generating {
                        // A transition INTO live speech while already
                        // backgrounded (lock-screen play, a chapter advancing
                        // under the lock screen) fires no scenePhase event —
                        // arm the grace here. The flag keeps the window scoped
                        // to real background use; foreground sessions rely on
                        // being foregrounded.
                        if self.isAppBackgrounded {
                            self.beginPlaybackGraceIfNeeded()
                        }
                    }
                    NowPlayingCenter.shared.publish(
                        title: self.nowPlayingTitle,
                        subtitle: self.nowPlayingSubtitle(),
                        artwork: self.nowPlayingArtworkImage(),
                        isPlaying: newState == .speaking,
                        progress: self.progress,
                        rate: Float(self.rateMultiplier)
                    )
                }
            }
        }
        activeEngine?.onProgress = { [weak self] value in
            Task { @MainActor in
                guard let self,
                      let activeEngine = activeEngine,
                      activeEngine === self.engine else { return }
                self.lastRawProgress = value
                let mapped = self.resumeBaseFraction
                    + (1 - self.resumeBaseFraction) * value
                self.progress = value > 0 ? min(1.0, mapped) : nil
                self.updateBookmarkChars(rawProgress: value)
                NowPlayingCenter.shared.publish(
                    title: self.nowPlayingTitle,
                    subtitle: self.nowPlayingSubtitle(),
                    artwork: self.nowPlayingArtworkImage(),
                    isPlaying: self.state == .speaking,
                    progress: self.progress,
                    rate: Float(self.rateMultiplier)
                )
            }
        }
        // Play-time character position — the read-along highlight's source of
        // truth (never schedule-ahead).
        activeEngine?.onPlayedChars = { [weak self] engineCharsDone in
            Task { @MainActor in
                guard let self,
                      let activeEngine = activeEngine,
                      activeEngine === self.engine else { return }
                self.updateReadAlong(engineCharsDone: engineCharsDone)
            }
        }
        activeEngine?.onFinished = { [weak self] in
            Task { @MainActor in
                guard let self,
                      let activeEngine = activeEngine,
                      activeEngine === self.engine else { return }
                // EXACT completion signal from the engine — the old code
                // guessed from a 0.98 progress heuristic, which missed the
                // last short chunk and stranded books mid-listen.
                self.lastRawProgress = 1.0
                let bookWasPlaying = self.onNaturalFinish != nil
                self.clearBookmark()
                // Keep the lock-screen surface alive across the chapter gap
                // (clearing it blanks Control Center mid-book): the next
                // chapter's speak() re-publishes once it starts generating.
                if bookWasPlaying {
                    NowPlayingCenter.shared.publish(
                        title: "Loading next chapter…",
                        subtitle: self.nowPlayingSubtitle(),
                        artwork: self.nowPlayingArtworkImage(),
                        isPlaying: false,
                        progress: nil,
                        rate: Float(self.rateMultiplier)
                    )
                }
                // End-of-chapter sleep timer: swallow the natural finish —
                // the chain stops HERE, no next-chapter publish, and the
                // bookmark is kept so resume lands on the chapter that just
                // ended (the listener can replay past it).
                if self.sleepTimer == .endOfChapter, bookWasPlaying {
                    self.sleepTimer = .off
                    self.lastRawProgress = 0
                    self.resumeBaseFraction = 0
                    self.nowPlayingTitle = nil
                    self.nowPlayingNoteId = nil
                    self.nowPlayingBookId = nil
                    self.finishAuditionIfActive()
                    self.endReadAlong()
                    self.onNaturalFinish = nil
                    self.endPlaybackGraceIfNeeded()
                    NowPlayingCenter.shared.clear()
                    return
                }
                self.onNaturalFinish?()
                self.lastRawProgress = 0
                self.resumeBaseFraction = 0
                self.nowPlayingTitle = nil
                self.nowPlayingNoteId = nil
                self.nowPlayingBookId = nil
                self.finishAuditionIfActive()
                self.endReadAlong()
                // Clear only when the book truly ended (onNaturalFinish
                // already cleared activeBook); the gap publish above is
                // replaced by the next chapter's generating publish.
                if self.onNaturalFinish == nil {
                    NowPlayingCenter.shared.clear()
                }
            }
        }
    }

    /// Play/pause/stop the note's text. `note` feeds the mini-player's title
    /// and jump-to-note tap; omitting it plays anonymous text.
    ///
    /// Books pass `book` instead (BookPlaybackRef): the bookmark then keys on
    /// bookId + chapterIndex, and when playback finishes NATURALLY the
    /// `onNaturalFinish` hook fires so BookPlaybackController can advance to
    /// the next chapter.
    struct BookPlaybackRef {
        let id: String
        let title: String
        let chapterIndex: Int
        /// UTF-16 offset into the chapter's speech text where a FRESH play
        /// should begin — the position the reader surface is showing. nil =
        /// the surface offered no usable position, so the stored bookmark
        /// decides (bookmark → chapter top, the historic behavior). 0 is
        /// meaningful too: the reader-mode Contents jump's explicit "this
        /// chapter from its start". BookPlaybackController fills it from the
        /// readers' reported positions; every other call site keeps the old
        /// priority by omitting it.
        var startOffset: Int? = nil
    }

    /// Set while a BOOK is playing; fired once on natural completion of the
    /// current chapter. A note taking over, an explicit stop, or an audition
    /// clears it.
    var onNaturalFinish: (() -> Void)?

    // MARK: - Background playback grace

    /// The scenePhase-background keep-alive. A BOUNDED grace window (~30 s,
    /// iOS-assigned), not a keep-alive: it bridges the vulnerable stretch
    /// where the state claims speech but no audio I/O is sounding yet —
    /// first-chunk generation, a chapter gap, a thermally throttled render.
    /// Once audio I/O is live, the background-audio assertion (plus the
    /// core's silence bridge and 10 s health check) carries the session.
    ///
    /// Armed when the app backgrounds with speech live, re-armed on a
    /// backgrounded state transition INTO speaking/generating (a lock-screen
    /// play tap fires no scenePhase event), and ended on idle, pause, and
    /// foreground return — so each backgrounding arms a FRESH window instead
    /// of inheriting the first task's expiry clock.
    private var playbackGraceTask: UIBackgroundTaskIdentifier = .invalid
    /// Tracks whether the app is currently backgrounded — set by
    /// SpeechnotesApp's scenePhase hook, read to decide whether a .speaking/
    /// .generating transition should (re-)arm the grace. (Setter is internal
    /// on purpose: SpeechnotesApp is the writer, not SpeechPlayer itself.)
    var isAppBackgrounded = false

    /// Arms the background grace if (and only if) speech is live. Idempotent.
    func beginPlaybackGraceIfNeeded() {
        guard state == .speaking || state == .generating else { return }
        guard playbackGraceTask == .invalid else { return }
        playbackGraceTask = UIApplication.shared.beginBackgroundTask(withName: "SpeechPlaybackGrace") { [weak self] in
            // Expiry is a DIAGNOSTIC event, not an error: with live audio
            // I/O the background-audio assertion keeps the process running
            // past it. But a death that follows an EXPIRY line within
            // seconds on a device log means the assertion was NOT holding —
            // exactly the correlation this line exists to expose.
            Log.shared.info("SpeechPlayer: background grace EXPIRED — from here only live audio I/O keeps the process running")
            self?.endPlaybackGraceIfNeeded()
        }
        Log.shared.info("SpeechPlayer: background grace armed for live speech (\(state))")
    }

    /// Ends the grace — idempotent, safe to call from any state transition
    /// that means "speech is over or paused" (natural finish, stop, abandon,
    /// pause) or from the system's expiration handler.
    func endPlaybackGraceIfNeeded() {
        guard playbackGraceTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(playbackGraceTask)
        playbackGraceTask = .invalid
    }

    private func nowPlayingSubtitle() -> String? { nowPlayingPayload.subtitle }
    /// Cached cover decode — see NowPlayingPayload.resolvedArtwork(). The
    /// old inline `UIImage(contentsOfFile:)` re-decoded the full-size cover
    /// JPEG on every progress tick (~3.3 Hz) because it sat in the publish
    /// call's argument list, past the throttle's reach (audit R18).
    private func nowPlayingArtworkImage() -> UIImage? {
        nowPlayingPayload.resolvedArtwork()
    }

    /// Lock-screen Previous/Next — wired to BookPlaybackController's chapter
    /// step. nil while a note (not book) is on; the buttons grey out.
    var onChapterSkip: ((Int) -> Void)?

    // MARK: - Sleep timer

    /// "Stop speaking after this" — user-set in the player bubble.
    enum SleepTimer: Equatable {
        case off
        /// Wall-clock minutes from now. One-shot: reaching it stops AND
        /// clears, like every podcast player.
        case minutes(Int)
        /// Stop when the current chapter/item finishes — ideal for books.
        case endOfChapter
    }
    @Published private(set) var sleepTimer: SleepTimer = .off
    private var sleepTimerTask: Task<Void, Never>?

    func setSleepTimer(_ timer: SleepTimer) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = timer
        switch timer {
        case .minutes(let minutes):
            sleepTimerTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                Log.shared.info("SpeechPlayer: sleep timer fired (\(minutes) min)")
                self.sleepTimer = .off
                self.stop()
            }
        case .endOfChapter:
            break // checked in the onFinished path
        case .off:
            break
        }
    }

    /// Remaining seconds on the armed sleep timer, for the lock-screen /
    /// background surface. Nil when nothing is armed. The minutes timer is
    /// wall-clock (Task.sleep), so the value is derived from the arming
    /// moment, not a live countdown the caller has to poll.
    var sleepTimerRemainingSeconds: TimeInterval? {
        if case .minutes(let minutes) = sleepTimer { return TimeInterval(minutes * 60) }
        return nil
    }

    func togglePlay(_ text: String, note: Note? = nil, book: BookPlaybackRef? = nil) {
        if isAuditioning {
            // A note taking control mid-audition ends the sample first.
            stop()
            return
        }
        // Before anything else: if our state claims speech but no engine has
        // a live session, reset through the same path an engine idle does.
        // This is the belt to rebuildEngine's braces — even a future path
        // that forgets the teardown can't wedge the player, because the very
        // next tap heals it.
        healStuckStateIfNeeded()
        // What does this tap MEAN? The identity decision lives in
        // SpeechLogic (CI-pinned): the same item the live session is playing
        // — or a transport-only tap carrying no identity (the mini-player) —
        // is a pause/resume; a DIFFERENT identified item is a takeover that
        // preserves the live item's bookmark and starts the tapped one. The
        // device-log bug this fixes: the old code resumed whatever was
        // paused regardless of which item the caller asked for.
        let requestedId = PlaybackTakeoverPolicy.identity(
            noteId: note?.id.uuidString,
            bookId: book?.id
        )
        let liveId = PlaybackTakeoverPolicy.identity(
            noteId: nowPlayingNoteId?.uuidString,
            bookId: nowPlayingBookId
        )
        let decision = PlaybackTakeoverPolicy.decide(
            requestedItemId: requestedId,
            liveItemId: liveId
        )
        // Anything that isn't a book speak ends book auto-advance and the
        // book's lock-screen dressing — but ONLY when the tap actually
        // hands playback over or starts fresh. A transport-only toggle of a
        // live book session must keep the chain, the payload and the
        // read-along exactly as they are (the mini-player pause/resume bug).
        if book == nil, decision != .transport {
            onNaturalFinish = nil
            nowPlayingPayload = NowPlayingPayload()
        }
        if decision == .takeoverKeepBookmark {
            // Preserve the live item's bookmark, end its session, reset to
            // idle — the tapped item then starts through the plain idle path
            // below. abandonLiveSession clears the lock-screen dressing, so
            // a book takeover re-asserts the chapter buttons (the controller
            // enables them BEFORE the speak call; the abandon would
            // otherwise undo that).
            abandonLiveSession(reason: "switching to another item", preservingBookmark: true)
            if book != nil {
                NowPlayingCenter.shared.setChapterSkipEnabled(true)
            }
        }
        switch state {
        case .generating:
            // Tapping during generation cancels a NOTE's pending speech.
            // For a BOOK the tap is far more likely a stray double-tap:
            // cancelling there would kill the chapter AND the auto-advance
            // chain, which reads as "the book stopped by itself". (A
            // takeover never reaches this case — it reset state to .idle
            // above.)
            if book == nil { stop() }
        case .speaking:
            engine?.pause()
        case .paused:
            claimPlaybackOwnership("resume")
            engine?.resume()
        case .idle:
            claimPlaybackOwnership("start")
            ensureNowPlayingWired()
            nowPlayingTitle = note?.title ?? book?.title
            nowPlayingNoteId = note?.id
            nowPlayingBookId = book?.id
            recordWidgetRecents(note: note, book: book)
            resumeBaseFraction = 0
            lastRawProgress = 0
            // The resume plan MUST be read before priming: primeBookmark
            // stamps charsDone: 0 into the very slot resumePlan reads, so
            // priming first made resume structurally impossible (and
            // destroyed the stored position) since 292df75 unified the two
            // bookmark stores. Each path calls beginReadAlong exactly once.
            if let note {
                if let plan = resumePlan(for: note.id, fullText: text) {
                    // Seed the in-flight mark at the resume offset, not 0: if
                    // the engine fails to start (or the process dies) before
                    // the first progress tick, the persisted bookmark still
                    // holds the position we just resumed from.
                    primeBookmark(noteId: note.id, fullText: text, charsDone: plan.offset)
                    resumeBaseFraction = Double(plan.offset) / Double(max(1, text.utf16.count))
                    engineSpeechOffset = plan.offset + Self.leadingWhitespaceUTF16(plan.suffix)
                    beginReadAlong(fullText: text, pieces: plan.pieces)
                    Log.shared.info("SpeechPlayer: resuming note at char \(plan.offset)/\(text.utf16.count)")
                    engine?.speak(plan.suffix, rateMultiplier: rateMultiplier)
                    return
                }
                primeBookmark(noteId: note.id, fullText: text)
                beginReadAlong(fullText: text)
            } else if let book {
                if let plan = resumeBookPlan(bookId: book.id, chapterIndex: book.chapterIndex, fullText: text) {
                    // Same rationale as the note branch: don't let a
                    // pre-first-tick failure erase the resumed position.
                    primeBookBookmark(bookId: book.id, chapterIndex: book.chapterIndex, fullText: text, charsDone: plan.offset)
                    resumeBaseFraction = Double(plan.offset) / Double(max(1, text.utf16.count))
                    engineSpeechOffset = plan.offset + Self.leadingWhitespaceUTF16(plan.suffix)
                    beginReadAlong(fullText: text, pieces: plan.pieces)
                    Log.shared.info("SpeechPlayer: resuming book \(book.id) ch\(book.chapterIndex) at char \(plan.offset)/\(text.utf16.count)")
                    engine?.speak(plan.suffix, rateMultiplier: rateMultiplier)
                    return
                }
                if let start = book.startOffset {
                    // No meaningful bookmark for this chapter — start where
                    // the reader IS (the page/scroll the surface reported),
                    // snapped to a sentence. Offset 0 lands here too: that is
                    // the Contents jump's explicit "this chapter from its
                    // start", and playFrom's zero-offset path is a clean
                    // restart that drops any stale slot. Without this, play
                    // always began at the chapter top — the user's "not from
                    // the page I'm viewing" report.
                    playFrom(text, at: start, book: book)
                    return
                }
                primeBookBookmark(bookId: book.id, chapterIndex: book.chapterIndex, fullText: text)
                beginReadAlong(fullText: text)
            } else {
                beginReadAlong(fullText: text)
            }
            engineSpeechOffset = Self.leadingWhitespaceUTF16(text)
            engine?.speak(text, rateMultiplier: rateMultiplier)
        }
    }

    /// An explicit stop is a deliberate end — do NOT let the idle callback
    /// persist a bookmark (which resumeIfBookmarkPending would replay on the
    /// next foreground), and do NOT auto-advance the book session.
    func stop() {
        clearBookmark()
        onNaturalFinish = nil
        engine?.stop()
        // Publish the idle transition directly. The engine's own idle
        // callback fails the identity guard here (we are not swapping, but
        // the same wedge mechanism applies when the engine reports idle for
        // a session we already consider over), so the player's own state
        // must not depend on it arriving.
        abandonLiveSession(reason: "explicit stop")
    }

    // MARK: - Single playback ownership (TTS ↔ audiobook)

    /// Fired the moment THIS player is about to produce audio — a fresh
    /// speak, a resume, an audition. SpeechnotesApp wires it to the
    /// audiobook player's takeover stop, which is what makes the ownership
    /// rule hold: TTS claiming the audio ends the audiobook through its own
    /// position-preserving stop, and the two surfaces can never sound
    /// together. One-directional per side — the audiobook's equivalent
    /// callback stops THIS player — so wiring both cannot recurse.
    var takesOverOtherPlayers: (() -> Void)?

    /// Ends a live TTS session because the OTHER playback surface (an
    /// audiobook) is taking the audio. The bookmark is PRESERVED — the
    /// note/book stays resumable where the listener left it; only the
    /// pipeline ends.
    func stopForExternalTakeover() {
        guard state != .idle else { return }
        abandonLiveSession(reason: "audiobook takeover", preservingBookmark: true)
    }

    /// Internal: fire the takeover callback before producing audio. Cheap by
    /// design — the audiobook side no-ops when nothing is loaded.
    private func claimPlaybackOwnership(_ source: String) {
        guard let takesOverOtherPlayers else { return }
        Log.shared.info("SpeechPlayer: claiming playback ownership (\(source))")
        takesOverOtherPlayers()
    }

    // MARK: - Voice auditions

    /// Speaks a short sample with a voice WITHOUT committing the selection —
    /// the picker's audition button. Tapping the sounding audition stops it;
    /// engine/voice are restored when the sample ends. No-op while a note is
    /// playing or the engine's model isn't downloaded.
    ///
    /// `commit: true` (the row tap in the picker) SELECTS the voice as part
    /// of the audition, so the sample's end restores nothing — the played
    /// voice IS the selection now. This is the "Kokoro voices can't persist"
    /// fix (2026-10-08): the old audition always queued a restore, so a
    /// tapped-and-heard voice snapped back to the previous one the moment
    /// the sample finished. `commit: false` (the waveform button) keeps the
    /// listen-only contract the button always had.
    func audition(voice codename: String, commit: Bool = true) {
        guard state == .idle, !isExporting else { return }
        if auditioningVoice == codename {
            stop()
            return
        }
        // Audition samples are not read-along content — make sure a stale
        // speech text from a previous note can't be highlighted.
        endReadAlong()

        // Resolve the codename to its engine kind — a Supertonic style code
        // auditioned while Kokoro is active would play through the wrong
        // engine. Kokoro codenames keep the CURRENT tier (the dial's choice).
        // Nano Edge shares Kokoro's codenames (same banks, same speaker),
        // so the Nano picker can only resolve while Nano is the active
        // kind — otherwise every nano audition would silently rebuild the
        // Kokoro engine.
        let targetKind: EngineKind
        if ModelManager.supertonicVoices.contains(codename) {
            targetKind = .supertonic
        } else if ModelManager.phononVoices.contains(codename) {
            targetKind = .phonon
        } else if engineKind == .nanoEdge, ModelManager.nanoEdgeVoices.contains(codename) {
            targetKind = .nanoEdge
        } else if ModelManager.knownVoices.contains(codename) {
            targetKind = .kokoro
        } else {
            return
        }

        // The engine must match the voice kind before we ask it to speak the
        // sample — otherwise the codename is silently fed to the wrong engine.
        if engineKind != targetKind {
            engineKind = targetKind
        }

        let modelReady: Bool
        switch targetKind {
        case .kokoro:
            modelReady = ModelManager.shared.isReady || ModelManager.shared.smallIsReady
        case .supertonic: modelReady = ModelManager.shared.supertonicIsReady
        case .phonon: modelReady = ModelManager.shared.phononIsReady
        case .nanoEdge: modelReady = ModelManager.shared.nanoIsReady
        case .system: modelReady = false
        }
        guard modelReady else { return }

        if preAuditionState == nil, !commit {
            preAuditionState = (engineKind, voice,
                                engineKind == .phonon ? phononVoice
                                    : engineKind == .nanoEdge ? nanoEdgeVoice
                                    : supertonicVoice)
        }
        switch targetKind {
        case .supertonic: supertonicVoice = codename
        case .phonon: phononVoice = codename
        case .nanoEdge: nanoEdgeVoice = codename
        case .kokoro: voice = codename
        case .system: break // single-voice engines need no assignment
        }
        if commit {
            // The tap selected this voice AND plays its sample — the
            // selection is the user's, so there is nothing to restore. The
            // recents list reflects the pick, as a plain select() would.
            var recent = UserDefaults.standard.stringArray(forKey: recentKey(for: targetKind)) ?? []
            recent.removeAll { $0 == codename }
            recent.insert(codename, at: 0)
            UserDefaults.standard.set(Array(recent.prefix(5)), forKey: recentKey(for: targetKind))
        }
        auditioningVoice = codename
        let name = VoiceCatalog.shortName(for: codename, kind: targetKind)
        Log.shared.info("SpeechPlayer: auditioning \(codename) (commit \(commit))")
        claimPlaybackOwnership("voice audition")
        engine?.speak(VoiceCatalog.auditionText(for: name), rateMultiplier: 1.0)
    }

    /// The recents key for an engine kind — the picker's own keys, spelled
    /// once so the audition's commit path and the sheet cannot drift apart.
    private func recentKey(for kind: EngineKind) -> String {
        switch kind {
        case .kokoro: return "recentKokoroVoices"
        case .nanoEdge: return "recentNanoEdgeVoices"
        case .supertonic: return "recentSupertonicVoices"
        case .phonon: return "recentPhononVoices"
        case .system: return "recentSystemVoices"
        }
    }

    /// An explicit selection made while an audition is still sounding wins:
    /// drop the queued restore (the sample keeps playing to its end).
    func cancelAuditionRestore() {
        preAuditionState = nil
    }

    /// Idle transition hook — restores whatever the audition changed, unless
    /// the user selected a voice mid-audition.
    /// Restores whatever the audition changed — but only when the engine is
    /// STILL the audition's engine. An explicit engine switch made while the
    /// sample was sounding must win: restoring the pre-audition kind would
    /// bounce the engine back (another rebuildEngine, another chance to
    /// wedge) after the user already chose. Only the voice assignments are
    /// restored; the kind is left as the user set it.
    private func finishAuditionIfActive() {
        guard auditioningVoice != nil else { return }
        if let saved = preAuditionState {
            preAuditionState = nil
            auditioningVoice = nil
            switch saved.kind {
            case .kokoro:
                voice = saved.voice
            case .supertonic:
                supertonicVoice = saved.secondaryVoice
            case .phonon:
                phononVoice = saved.secondaryVoice
            case .nanoEdge:
                nanoEdgeVoice = saved.secondaryVoice
            case .system:
                break
            }
            if engineKind == saved.kind {
                engineKind = saved.kind
            }
        } else {
            auditioningVoice = nil
        }
    }

    // MARK: - WAV export

    var isExporting: Bool {
        if case .running = exportState { return true }
        return false
    }

    func export(_ text: String, title: String? = nil) {
        guard case .idle = exportState else { return }
        guard usingSystemFallback == false, engineKind != .system else {
            exportState = .failed("Export needs a neural engine — download a Kokoro model in Settings first.")
            return
        }

        stop()
        shareURL = nil
        exportState = .running(0)
        Log.shared.info("SpeechPlayer: exporting note to WAV")

        let progress: (Double) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.isExporting else { return }
                self.exportState = .running(value)
            }
        }
        let finish: (Result<URL, Error>) -> Void = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let url):
                    self.shareURL = url
                    self.exportState = .idle
                case .failure(let error):
                    self.exportState = .failed(error.localizedDescription)
                }
            }
        }

        if engineKind == .supertonic, let supertonicEngine {
            supertonicEngine.renderWAV(text: text, title: title, onChunkProgress: progress, completion: finish)
        } else if engineKind == .nanoEdge, let nanoEngine {
            nanoEngine.renderWAV(text: text, title: title, onChunkProgress: progress, completion: finish)
        } else if engineKind == .phonon, let phononEngine {
            phononEngine.renderWAV(text: text, title: title, onChunkProgress: progress, completion: finish)
        } else if let onnxEngine {
            onnxEngine.renderWAV(text: text, title: title, onChunkProgress: progress, completion: finish)
        } else {
            exportState = .failed("No neural engine available — download a model in Settings first.")
        }
    }

    func dismissExportError() {
        if case .failed = exportState { exportState = .idle }
    }
}
