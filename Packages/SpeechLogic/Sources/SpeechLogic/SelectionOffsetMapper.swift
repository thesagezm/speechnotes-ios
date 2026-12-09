//
//  SelectionOffsetMapper.swift
//  SpeechLogic
//
//  Maps a selection made in a RENDERED surface onto the same place in the
//  text the SPEECH engine reads.
//
//  Why this exists: the reader surfaces and the engine do not read the same
//  string. A book's web reader hands over the DOM's own block text (soft
//  wrapped lines, tabs, non-breaking spaces, entities already decoded), the
//  note preview hands over text it built from the markdown AST, and the
//  engine reads the chapter's EXTRACTED — and sanitised — text. The three
//  carry the same words but never the same bytes, so "start reading here"
//  cannot be a byte offset copied across.
//
//  The mapper therefore normalises whitespace on BOTH sides while recording
//  where every normalised character came from, finds the block inside the
//  speech text, adds the intra-block offset, and maps the result back onto
//  the ORIGINAL speech offset. Whitespace is the only difference it can
//  bridge safely: it never reorders, drops or rewrites a word.
//
//  Pure string work by design — it lives in the SpeechLogic package, so the
//  logic-tests job in CI exercises it on every push.
//

import Foundation

/// Maps a selection in a rendered surface onto an offset in the speech text.
public enum SelectionOffsetMapper {

    /// The speech offset of a selection's START.
    ///
    /// - Parameters:
    ///   - blockText: the text of the block the selection sits in (the
    ///     paragraph / list item / DOM element the selection belongs to).
    ///   - blockOffset: the selection's start, as a UTF-16 offset into
    ///     `blockText`.
    ///   - speechText: the text the engine will speak.
    /// - Returns: the matching UTF-16 offset into `speechText`, or nil when
    ///   the block cannot be found in it (the caller then falls back to
    ///   searching the SELECTED text alone).
    public static func speechOffset(blockText: String, blockOffset: Int, speechText: String) -> Int? {
        guard blockOffset >= 0, blockOffset <= blockText.utf16.count else { return nil }
        let block = Normalized(blockText)
        let speech = Normalized(speechText)
        guard !block.text.isEmpty, !speech.text.isEmpty else { return nil }
        guard let match = speech.text.range(of: block.text) else { return nil }
        let matchStart = speech.text.distance(from: speech.text.startIndex, to: match.lowerBound)
        // The intra-block offset indexes the ORIGINAL block text; the
        // normalised text is what was searched, so the offset has to be
        // translated first (whitespace runs collapse, and a collapsed run
        // still occupies one position).
        let inner = block.normalizedIndex(atOrAfter: blockOffset)
        let target = matchStart + inner
        guard target >= 0, target < speech.map.count else { return nil }
        return speech.map[target]
    }

    /// The speech offset of a selected passage — the fallback for when the
    /// CONTAINING block cannot be found in the speech text (a deck's shape
    /// text, a PDF page's extracted prose, a block the extraction re-flowed).
    ///
    /// - Parameters:
    ///   - selectedText: the selected passage.
    ///   - speechText: the text the engine will speak.
    /// - Returns: the matching UTF-16 offset into `speechText`, or nil when
    ///   the passage does not occur in it.
    public static func speechOffset(selectedText: String, speechText: String) -> Int? {
        let selection = Normalized(selectedText)
        let speech = Normalized(speechText)
        guard !selection.text.isEmpty, !speech.text.isEmpty else { return nil }
        guard let match = speech.text.range(of: selection.text) else { return nil }
        let start = speech.text.distance(from: speech.text.startIndex, to: match.lowerBound)
        return speech.map[start]
    }

    // MARK: - PDF selections

    /// How much of a PDF selection is matched, in normalised characters. The
    /// scan for it is a plain one and a page is a few thousand characters,
    /// so the needle is cut; a passage's first words place it as surely as
    /// its last would.
    private static let pdfMatchLimit = 60

    /// A PDF text selection as the reader hands it over: what PDFKit reports
    /// about it at the moment "Read from here" was chosen.
    public struct PdfTextSelection: Sendable {
        /// The selection's text (`PDFSelection.string`).
        public let text: String
        /// The page's string, in PDFKit's order (`PDFPage.string`).
        public let pageText: String
        /// The page the selection starts on.
        public let pageIndex: Int
        /// The selection's start, as a UTF-16 index into `pageText`
        /// (`PDFSelection.range(at:onPage:)`), or nil when PDFKit reports
        /// none.
        public let location: Int?
        /// Where the selection sits in the page's READING order, 0 (first)
        /// to 1 (last) — the order the engine reads the page in: top to
        /// bottom, the left column before the right. It is what tells two
        /// occurrences of one word apart; nil leaves that to the text alone.
        public let readingOrderFraction: Double?

        public init(
            text: String,
            pageText: String,
            pageIndex: Int,
            location: Int?,
            readingOrderFraction: Double?
        ) {
            self.text = text
            self.pageText = pageText
            self.pageIndex = pageIndex
            self.location = location
            self.readingOrderFraction = readingOrderFraction
        }
    }

    /// The speech offset of a PDF text selection.
    ///
    /// A PDF has no block to match a selection against, and the page it was
    /// made on is one string in PDFKit's order (`PDFPage.string`) and
    /// another in the speech text: a two-column page is split at its gutter
    /// and read left, then right, and every page is normalised before it is
    /// spoken (ligatures unfolded, hyphenated line breaks joined). So the
    /// page is located in the speech text FIRST — by the sidecar the
    /// extraction writes beside it — and the selection is looked for inside
    /// that stretch only. That is what keeps a common word from matching its
    /// first occurrence anywhere in the chapter.
    ///
    /// In order:
    /// 1. ONE place on the page carries the selection with the rest of its
    ///    line in front of it (the whole prefix, on the page's first line).
    ///    The text from the line's start to the selection's is specific
    ///    evidence — too specific to be a common word's accident — and it
    ///    is believed unless the page's geometry contradicts it. It can
    ///    mislead exactly once: at a two-column page's column boundary,
    ///    where the left column's last line really is followed by the right
    ///    column's first word.
    /// 2. The selection alone, everywhere it occurs on the page. Of several,
    ///    the one nearest where the selection ought to be: its place in the
    ///    reading order when the reader could measure it, else its index in
    ///    `pageText` as a fraction of the page — which a two-column page
    ///    scrambles, PDFKit reading across the gutter. With neither, the
    ///    first.
    /// 3. The page's first character. A selection nothing on the page reads
    ///    like (a page whose speech came from OCR) starts the voice at the
    ///    top of the page the reader chose — the PDF's own unit — rather
    ///    than nowhere.
    ///
    /// A page the sidecar does not know (a cache from before it existed) is
    /// searched as the whole chapter, by the passage alone.
    ///
    /// - Parameters:
    ///   - pdfSelection: the selection, as PDFKit reports it.
    ///   - pageOffsets: the chapter's page-offset sidecar.
    ///   - speechText: the chapter's text the engine will speak.
    /// - Returns: a UTF-16 offset into `speechText`, or nil when there is no
    ///   selected text or no speech text to find it in.
    public static func speechOffset(
        pdfSelection selection: PdfTextSelection,
        pageOffsets: [PdfPageOffset],
        speechText: String
    ) -> Int? {
        let folded = pdfFold(selection.text)
        let needle = Normalized(folded)
        guard !needle.text.isEmpty, !speechText.isEmpty else { return nil }
        let pageLength = selection.pageText.utf16.count
        // PDFKit reports "no range" as NSNotFound; anything off the page
        // means the same.
        let location = selection.location.flatMap { $0 >= 0 && $0 <= pageLength ? $0 : nil }

        // The page's stretch of the speech text: from its own entry in the
        // sidecar to the next entry after it — a page with no text gets no
        // entry, so that can be several pages on — or to the end.
        guard let pageStart = pageOffsets.first(where: { $0.page == selection.pageIndex })?.utf16Offset,
              pageStart >= 0, pageStart < speechText.utf16.count else {
            return speechOffset(selectedText: folded, speechText: speechText)
        }
        let pageEnd = pageOffsets.map(\.utf16Offset).sorted().first { $0 > pageStart }
            ?? speechText.utf16.count
        let pageSpeech = String(
            decoding: speechText.utf16.dropFirst(pageStart).prefix(pageEnd - pageStart),
            as: UTF16.self
        )
        let haystack = Normalized(pageSpeech)
        guard !haystack.text.isEmpty else { return pageStart }

        // The selection alone, everywhere on the page.
        let headHits = occurrences(of: Array(needle.text.prefix(pdfMatchLimit)), in: haystack)

        // With the rest of its own line in front of it. Indexes are into the
        // normalised page, where the SELECTION starts.
        var lineHits: [Int] = []
        if let location, location > 0 {
            let prefix = String(decoding: selection.pageText.utf16.prefix(location), as: UTF16.self)
            let lineStart = prefix.lastIndex(where: { $0 == "\n" || $0 == "\r" })
                .map { prefix.index(after: $0) } ?? prefix.startIndex
            let linePrefixRaw = pdfFold(String(prefix[lineStart...]))
            let linePrefix = Normalized(linePrefixRaw)
            // Normalising drops the whitespace that separated the two, so a
            // space stands in for it — unless there was none, a selection
            // that begins inside a word.
            let spaced = linePrefixRaw.last?.isWhitespace == true || folded.first?.isWhitespace == true
            let lineBlock = linePrefix.text + (spaced ? " " : "")
                + String(needle.text.prefix(pdfMatchLimit))
            lineHits = occurrences(of: Array(lineBlock), in: haystack)
                .map { $0 + linePrefix.count + (spaced ? 1 : 0) }
        }

        // Where the selection ought to be, in normalised characters: by its
        // place in the reading order when the reader could measure it, else
        // by where PDFKit's own string puts it.
        let fraction = selection.readingOrderFraction.flatMap { $0 >= 0 && $0 <= 1 ? $0 : nil }
            ?? location.map { Double($0) / Double(max(pageLength, 1)) }
        let estimate = fraction.map { Int((Double(haystack.count) * $0).rounded()) }
        // How far a line's context may sit from that and still be believed:
        // a quarter of the page. Text is not spread evenly down a page —
        // headings, figures, tables — so the estimate is a neighbourhood,
        // not a point.
        let tolerance = haystack.count / 4

        // 1. One line's context, not contradicted.
        if lineHits.count == 1, let lineHit = lineHits.first,
           estimate.map({ abs(lineHit - $0) <= tolerance }) ?? true {
            return pageStart + haystack.map[lineHit]
        }
        // 2. The selection alone, nearest.
        if let nearest = nearest(headHits, to: estimate) {
            return pageStart + haystack.map[nearest]
        }
        // 3. Nothing on this page reads like the selection.
        return pageStart
    }

    /// NFKC — the first thing `PdfText.normalize` does to a page. A
    /// selection straight from PDFKit can still carry what the speech text
    /// has had unfolded: the "ﬁ" of an embedded font, "fi" to the engine.
    private static func pdfFold(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
    }

    /// The hit nearest `estimate` — the first when there is no estimate.
    private static func nearest(_ hits: [Int], to estimate: Int?) -> Int? {
        guard let estimate else { return hits.first }
        return hits.min { abs($0 - estimate) < abs($1 - estimate) } ?? hits.first
    }

    /// Every place `needle` occurs in `haystack`, as indexes into the
    /// normalised text, left to right. A plain scan, so its cost is the
    /// page times the (cut) needle.
    private static func occurrences(of needle: [Character], in haystack: Normalized) -> [Int] {
        let characters = haystack.characters
        guard !needle.isEmpty, characters.count >= needle.count else { return [] }
        var found: [Int] = []
        for start in 0...(characters.count - needle.count) {
            guard characters[start] == needle[0] else { continue }
            var same = true
            for offset in 1..<needle.count where characters[start + offset] != needle[offset] {
                same = false
                break
            }
            if same { found.append(start) }
        }
        return found
    }

    // MARK: - Normalisation

    /// A whitespace-normalised string plus, for every normalised character,
    /// the UTF-16 offset it came from.
    ///
    /// The rules: every run of whitespace becomes ONE space, leading and
    /// trailing whitespace disappears, and nothing else is touched. The map
    /// has one extra trailing entry (the original's length) so an offset
    /// that sits at the very end of a block still resolves.
    private struct Normalized {
        let text: String
        /// The normalised characters, one per map entry but the last —
        /// `characters[i]` came from `map[i]`.
        let characters: [Character]
        /// `map[i]` = the UTF-16 offset in the ORIGINAL string of the i-th
        /// normalised character; `map[characters.count]` = the original's
        /// length.
        let map: [Int]

        /// The number of normalised characters.
        var count: Int { characters.count }

        init(_ original: String) {
            var characters: [Character] = []
            var offsets: [Int] = []
            var cursor = 0
            var pendingSpace = false
            var spaceOrigin = 0
            var emittedAny = false
            for character in original {
                let start = cursor
                cursor += character.utf16.count
                if character.isWhitespace {
                    // A run of whitespace collapses into ONE space; the run
                    // carries no content, so it is anchored at the run's
                    // FIRST character — that keeps every later character's
                    // offset equal to its original one.
                    if emittedAny, !pendingSpace {
                        pendingSpace = true
                        spaceOrigin = start
                    }
                    continue
                }
                if pendingSpace {
                    characters.append(" ")
                    offsets.append(spaceOrigin)
                    pendingSpace = false
                }
                characters.append(character)
                offsets.append(start)
                emittedAny = true
            }
            self.text = String(characters)
            self.characters = characters
            self.map = offsets + [original.utf16.count]
        }

        /// The index of the first normalised character that starts at or
        /// after the original UTF-16 `offset`. Binary search — `map` is
        /// non-decreasing.
        func normalizedIndex(atOrAfter offset: Int) -> Int {
            if offset <= 0 { return 0 }
            var low = 0
            var high = map.count - 1
            while low < high {
                let mid = (low + high) / 2
                if map[mid] < offset {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }
    }
}
