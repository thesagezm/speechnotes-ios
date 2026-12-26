import Foundation
import Markdown

/// Markdown → speech text + reading-view blocks.
///
/// The parser underneath is cmark-gfm — GitHub's own engine, via
/// apple/swift-markdown — so GFM syntax (tables, task lists, strikethrough,
/// autolinks, reference links) parses by SPEC. The hand-rolled scanner this
/// replaced drifted on exactly the constructs real notes carry (nested
/// emphasis, tables with ragged rows, `*_mixed_` markers); a spec parser
/// also gives the plugin work a real AST to hang off.
///
/// Two outputs come from the same parsed document:
///  • `plainText(_:)` — syntax-stripped text for TTS and the read-along view
///    (what the engine hears == what the read-along shows, so SentenceChunker
///    offsets stay in sync).
///  • `blocks(_:)` — structured blocks for the preview; paragraphs and
///    headings carry `StyledSpan`s so the display layer styles emphasis from
///    the AST instead of re-tokenizing with a regex (which styled inline
///    code at a FIXED Dynamic Type size — the "font thickness/spacing is not
///    uniform" report — and mangled whatever the regex misjudged).
public enum MarkdownText {

    // MARK: - Public models

    public enum MarkdownBlock: Equatable, Sendable {
        case heading(level: Int, text: String, spans: [StyledSpan])
        /// Single line breaks are CONTENT here (notes semantics — a soft
        /// break is how people write lists of lines; GFM would render it as
        /// a space).
        case paragraph(text: String, spans: [StyledSpan])
        case bulletList(items: [ListItem])
        /// `start` is the number the first top-level item wears — the
        /// source's own (`3. foo` starts at 3), and the continuation number
        /// when the reading view cuts a very long list into pieces.
        case orderedList(items: [ListItem], start: Int)
        case quote(String, spans: [StyledSpan])
        case code(language: String?, text: String)
        case divider
        case image(alt: String, url: String)
        case table(headers: [[StyledSpan]], rows: [[[StyledSpan]]])
        /// A standalone formula (`$$…$$`) — its own centred line.
        case math(display: String, spoken: String)
    }

    /// A list item. `level` is the nesting depth (0 = top level), straight
    /// from the AST — the old indent-rank heuristic is gone.
    public struct ListItem: Equatable, Hashable, Sendable {
        public let level: Int
        public let text: String
        public let isTask: Bool
        public let isDone: Bool
        public let spans: [StyledSpan]
        public init(level: Int = 0, text: String, isTask: Bool = false, isDone: Bool = false, spans: [StyledSpan] = []) {
            self.level = level
            self.text = text
            self.isTask = isTask
            self.isDone = isDone
            self.spans = spans
        }
    }

    /// One styled piece of inline content, straight from the GFM AST.
    /// Flags compose: a nested **_both_** arrives with `bold` AND `italic`.
    /// `linkURL`/`image…` carry the runs the display layer turns into real
    /// links and images.
    ///
    /// A maths span carries the DISPLAY text in `text` (what the reader
    /// sees — `β`, `∑`) and the SPOKEN text in `math.spoken` (what the
    /// engine says — "beta", "sum"). The two are different strings on
    /// purpose: the glyphs are outside the engines' phoneme vocabulary, so
    /// the engine gets words while the screen gets symbols.
    public struct StyledSpan: Equatable, Hashable, Sendable {
        public var text: String
        public var bold: Bool
        public var italic: Bool
        public var code: Bool
        public var strike: Bool
        public var linkURL: String?
        public var imageAlt: String?
        public var imageURL: String?
        /// The maths region this span came from. nil for everything else.
        public var math: MathNotation.Segment?
        /// What the engine says in place of `text`. nil for prose, which is
        /// spoken as written. A list marker or a rule folded into a quote or
        /// a list item sets it empty: the eye needs the bullet, the engine
        /// does not.
        public var spokenOverride: String?

        public init(
            text: String,
            bold: Bool = false,
            italic: Bool = false,
            code: Bool = false,
            strike: Bool = false,
            linkURL: String? = nil,
            imageAlt: String? = nil,
            imageURL: String? = nil,
            math: MathNotation.Segment? = nil,
            spokenOverride: String? = nil
        ) {
            self.text = text
            self.bold = bold
            self.italic = italic
            self.code = code
            self.strike = strike
            self.linkURL = linkURL
            self.imageAlt = imageAlt
            self.imageURL = imageURL
            self.math = math
            self.spokenOverride = spokenOverride
        }

        /// A plain, unstyled span — the fallback every consumer uses when a
        /// block carries no AST spans.
        public static func plain(_ text: String) -> StyledSpan {
            StyledSpan(text: text)
        }

        public var isImage: Bool { imageURL != nil }
        /// True for a maths span (inline formula or symbol).
        public var isMath: Bool { math != nil }
        /// The spoken form of this span — the maths words for a formula, its
        /// own text for everything else.
        public var spoken: String { spokenOverride ?? math?.spoken ?? text }
    }

    // MARK: - List markers

    /// The marker each item of an ORDERED list wears: "1.", "2.", "3." …
    ///
    /// GFM numbers every NESTING LEVEL on its own: the first item under a
    /// new parent starts at 1 again. The marker used to be the item's
    /// index in the whole list, so a nested list read "1. 2. 3. 4." across
    /// two levels — the second level continued the first's count, and the
    /// reader saw a list that never restarted.
    ///
    /// A task item still takes a number (it occupies a line of the list),
    /// even though the reader sees a checkbox in its place — the count
    /// after it must not shift.
    ///
    /// PURE: the marker is the same string for the SwiftUI renderer and
    /// for the native text view, so the two can never disagree about what
    /// a list looks like.
    public static func orderedListMarkers(
        for items: [ListItem],
        start: Int = 1
    ) -> [String] {
        // One counter per nesting level. `counters[0]` is the top level's,
        // and it opens one BELOW the list's start so the first item lands
        // on it (a list that starts at 3 numbers 3, 4, 5…). Deeper levels
        // always open at 1.
        var counters: [Int: Int] = [0: max(0, start - 1)]
        var markers: [String] = []
        markers.reserveCapacity(items.count)
        var previousLevel = 0
        for item in items {
            let level = max(0, item.level)
            // Climbing back out of a level ENDS that level's run: the
            // deeper counters restart, so the next parent gets its own
            // "1." — never the continuation of the previous parent's.
            if level < previousLevel {
                for deeper in counters.keys where deeper > level {
                    counters[deeper] = 0
                }
            }
            let number = (counters[level] ?? 0) + 1
            counters[level] = number
            markers.append("\(number).")
            previousLevel = level
        }
        return markers
    }

    /// The marker each item of a BULLET list wears: "•".
    ///
    /// One marker for every item — a bullet list has no numbering to
    /// get wrong, but the shape is kept so both renderers take the same
    /// path.
    public static func bulletListMarkers(for items: [ListItem]) -> [String] {
        Array(repeating: "•", count: items.count)
    }

    /// Inline run for the preview: text, native images, tappable links.
    public enum InlineRun: Equatable {
        /// A styled piece of prose. The flags come from the AST — cmark
        /// strips the `**`/`*` markers and sets them here, so the display
        /// layer styles from the flags rather than re-tokenizing the text
        /// with a regex (which could only find markers the AST had already
        /// removed).
        case text(String, bold: Bool, italic: Bool, code: Bool, strike: Bool)
        case image(alt: String, url: String)
        case link(label: String, url: String)
        /// A formula — the display text and the spoken text travel together,
        /// because the preview needs one and the engine needs the other.
        case math(display: String, spoken: String)
    }

    /// `[label]: url "title"` definition, used to resolve reference links.
    public struct LinkReference: Equatable, Hashable {
        public let label: String
        public let url: String
        public let title: String?
    }

    // MARK: - Regex cache (speech-stripping and the editing layer still
    // work on RAW text; the AST is the display parser)

    private static let regexLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    private static func rx(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        regexLock.lock(); defer { regexLock.unlock() }
        if let cached = regexCache[key] { return cached }
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        regexCache[key] = compiled
        return compiled
    }

    private static func replacePatterns(
        _ input: String, pattern: String, with template: String,
        options: NSRegularExpression.Options = []
    ) -> String {
        guard let regex = rx(pattern, options: options) else { return input }
        let ns = input as NSString
        return regex.stringByReplacingMatches(
            in: input, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: template
        )
    }

    private static func replaceMatches(
        in input: String, pattern: String,
        handler: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex = rx(pattern) else { return input }
        let ns = input as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: input, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard match.range.location >= cursor else { continue }
            if match.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            out += handler(match, ns)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { out += ns.substring(from: cursor) }
        return out
    }

    static func normalize(_ markdown: String) -> String {
        markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: - Speech text

    /// Markdown → plain text for speech + read-along. Derived from the same
    /// parsed document as the preview. Task items read "To do: …" /
    /// "Done: …", tables read row-wise, code is kept verbatim.
    ///
    /// The result passes through `SpeechSanitizer.clean` last: a note carries
    /// whatever a paste or an import brought in — soft hyphens from a copied
    /// PDF line, zero-width joiners, control bytes — and the engines fail on
    /// exactly those. Cleaning here rather than at the engine boundary keeps
    /// the read-along rendering equal to what is spoken.
    public static func plainText(_ markdown: String) -> String {
        // Speakability: an UNRESOLVED reference link stays literal in the
        // AST (`[label][missing]`), and the engine reading bracket soup was
        // the v1.5 report — speak the label instead. Resolved links are
        // already clean (the AST carries their text).
        let refs = Set(linkReferences(in: markdown).keys)
        let spokenBlocks = blocks(markdown)
        let spoken = spokenBlocks
            .compactMap { block -> String? in
                let text = blockText(for: block, math: .spoken)
                return text.isEmpty ? nil : text
            }
            .joined(separator: "\n\n")
        // The rewrite runs on the FINAL spoken string, not on the spans one
        // by one: the raw `[label][missing]` can straddle two AST spans, and
        // a per-span rewrite would miss it. (Rewriting the paragraph's
        // `text` field alone was not enough either — the SPEECH path reads
        // the spans, and a maths span speaks its words rather than its
        // glyphs.)
        let readable = unresolvedReferences(spoken, defined: refs)
        return SpeechSanitizer.clean(readable)
    }

    /// Markdown → the text a READER sees: the same document, with every
    /// maths region in its DISPLAY form (`E = mc²`, `β`, `∑`).
    ///
    /// This is the export path — a shared PDF or a plain-text file is a
    /// DOCUMENT, not a performance of the note. Exporting the spoken form
    /// ("E equals mc to the power of 2") puts the engine's words in the
    /// reader's file; the glyphs are what the note actually says.
    ///
    /// The speech path (`plainText`) is unchanged: the engine still hears
    /// words, because the engines have no phoneme for the glyphs.
    public static func displayText(_ markdown: String) -> String {
        let refs = Set(linkReferences(in: markdown).keys)
        let rendered = blocks(markdown)
            .compactMap { block -> String? in
                let text = blockText(for: block, math: .display)
                return text.isEmpty ? nil : text
            }
            .joined(separator: "\n\n")
        // The same unresolved-reference rewrite the speech path applies: an
        // exported document must not carry `[label][missing]` bracket soup.
        let readable = unresolvedReferences(rendered, defined: refs)
        // `displaySafe`, not `clean`: a shared file is a document, so emoji
        // the user typed are CONTENT and must survive. The control bytes and
        // zero-width junk are not.
        return SpeechSanitizer.displaySafe(readable)
    }

    /// `[label][key]` → `label` for every reference whose key is not
    /// defined. A bare `[word]` stays literal (CommonMark leaves unresolved
    /// shortcut references alone, and stripping every bracket would eat the
    /// deliberate ones).
    private static func unresolvedReferences(_ text: String, defined: Set<String>) -> String {
        guard text.contains("][") else { return text }
        return replaceMatches(in: text, pattern: #"(?<!!)\[([^\]]+)\]\[([^\]]*)\]"#) { match, ns in
            let label = ns.substring(with: match.range(at: 1))
            let key = ns.substring(with: match.range(at: 2)).lowercased()
            let lookup = key.isEmpty ? label.lowercased() : key
            return defined.contains(lookup) ? ns.substring(with: match.range) : label
        }
    }

    /// Which form of the maths a consumer gets.
    enum MathForm: Equatable {
        /// The engine's form: words ("beta", "sum from i equals 1").
        case spoken
        /// The reader's form: glyphs ("β", "∑_i=1^n").
        case display
    }

    /// The text of one block, in the requested maths form.
    ///
    /// The AST already resolved every inline construct (escapes, links,
    /// emphasis) — the span text is what a reader sees, so it is what the
    /// engine says. No re-stripping: speechInline on resolved text would
    /// eat the LITERAL markers GFM deliberately kept (an escaped `\*`).
    ///
    /// MATHS is the one exception: the reader sees `β` and `∑`, but the
    /// engines have no phoneme for those glyphs — they skip them or
    /// pronounce a name nobody asked for. A maths span therefore speaks
    /// its WORD form ("beta", "sum"), while everything else speaks its
    /// text. This is the whole reason `StyledSpan` carries two strings.
    static func blockText(for block: MarkdownBlock, math: MathForm) -> String {
        func plain(_ spans: [StyledSpan]) -> String {
            switch math {
            case .spoken: return spans.map(\.spoken).joined()
            case .display: return spans.map(\.text).joined()
            }
        }
        switch block {
        case .heading, .paragraph:
            // The SPANS carry both forms (the maths span has the glyphs in
            // `text` and the words in `math.spoken`), so the block's own
            // `text` field is not used here.
            return plain(blockSpans(block))
        case .bulletList(let items), .orderedList(let items, _):
            return items.map { item -> String in
                let body = item.spans.isEmpty ? item.text : plain(item.spans)
                if item.isTask { return (item.isDone ? "Done: " : "To do: ") + body }
                return body
            }.joined(separator: "\n")
        case .quote:
            return plain(blockSpans(block))
        case .code(_, let text):
            return text
        case .divider:
            return ""
        case .image(let alt, _):
            return alt
        case .math(let display, let spoken):
            return math == .spoken ? spoken : display
        case .table(let headers, let rows):
            func cell(_ spans: [StyledSpan]) -> String { plain(spans) }
            var lines = [headers.map(cell).joined(separator: ", ")]
            for row in rows {
                lines.append(row.map(cell).joined(separator: ", "))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// The spans of a block, for the speech path.
    static func blockSpans(_ block: MarkdownBlock) -> [StyledSpan] {
        switch block {
        case .heading(_, _, let spans): return spans
        case .paragraph(_, let spans): return spans
        case .quote(_, let spans): return spans
        default: return []
        }
    }

    /// A block as the LINES a quote or a list item folds it into — text and
    /// spans together, so a list, a table or a formula nested in either
    /// loses nothing on its way into the parent's one span list. Lists keep
    /// their markers (for the eye only), code its style, an image its run.
    static func displayLines(of block: MarkdownBlock) -> [(text: String, spans: [StyledSpan])] {
        switch block {
        case .heading(_, let text, let spans), .paragraph(let text, let spans), .quote(let text, let spans):
            return [(text, spans)]
        case .bulletList(let items):
            return listLines(items, markers: bulletListMarkers(for: items))
        case .orderedList(let items, let start):
            return listLines(items, markers: orderedListMarkers(for: items, start: start))
        case .code(_, let text):
            return [(text, [StyledSpan(text: text, code: true)])]
        case .divider:
            return [("———", [StyledSpan(text: "———", spokenOverride: "")])]
        case .image(let alt, let url):
            return [(alt, [StyledSpan(text: alt, imageAlt: alt, imageURL: url)])]
        case .math(let display, let spoken):
            let formula = MathNotation.Segment(source: display, display: display, spoken: spoken, isBare: false, isDisplay: true)
            return [(display, [StyledSpan(text: display, math: formula)])]
        case .table(let headers, let rows):
            // A header line, then one line per row, cells joined by commas.
            return tableLines([headers] + rows)
        }
    }

    /// A table's rows, each as one line of comma-separated cells (the
    /// header row first) — the form a table takes inside a quote.
    private static func tableLines(_ rows: [[[StyledSpan]]]) -> [(text: String, spans: [StyledSpan])] {
        rows.map { cells in
            var spans: [StyledSpan] = []
            for (index, cell) in cells.enumerated() {
                if index > 0 { spans.append(.plain(", ")) }
                spans.append(contentsOf: cell)
            }
            return (spans.map(\.text).joined(), spans)
        }
    }

    /// One line per item, each opening with its marker — or its checkbox,
    /// for a task — at its nesting indent.
    static func listLines(_ items: [ListItem], markers: [String]) -> [(text: String, spans: [StyledSpan])] {
        items.enumerated().map { index, item in
            let lead: StyledSpan
            if item.isTask {
                lead = StyledSpan(text: item.isDone ? "☑ " : "☐ ",
                                  spokenOverride: item.isDone ? "Done: " : "To do: ")
            } else {
                lead = StyledSpan(
                    text: String(repeating: "  ", count: max(0, item.level)) + (index < markers.count ? markers[index] : "•") + " ",
                    spokenOverride: ""
                )
            }
            let spans = [lead] + (item.spans.isEmpty ? [.plain(item.text)] : item.spans)
            return (spans.map(\.text).joined(), spans)
        }
    }

    /// Lines joined into one span list with a break between them.
    static func joinedLines(_ lines: [[StyledSpan]]) -> [StyledSpan] {
        var out: [StyledSpan] = []
        for line in lines {
            if !out.isEmpty { out.append(StyledSpan(text: "\n")) }
            out.append(contentsOf: line)
        }
        return out
    }

    /// A code block's body: maths tokens restored, the fence's own trailing
    /// newline dropped — it is structure, not content.
    static func codeText(_ raw: String) -> String {
        var body = restoreMath(raw)
        if body.hasSuffix("\n") { body.removeLast() }
        return body
    }

    /// Strips inline syntax from one chunk of RAW text (the editing path —
    /// speech while the draft is unrendered). AST-derived text is already
    /// stripped, so this is only ever fed raw drafts and table cells.
    /// Escape-protected so `\*never italic\*` survives emphasis stripping.
    public static func speechInline(_ text: String, references: [String: LinkReference] = [:]) -> String {
        guard !text.isEmpty else { return text }

        // 0. Maths FIRST, on the truly raw text: the maths reader pairs
        // `$…$`, and the `\%` inside a body is the LaTeX it exists to
        // read. After protectEscapes those backslashes are invisible
        // sentinels and `$45\%$` stops looking like maths.
        var line = MathNotation.spokenText(in: text)

        // 1. Protect backslash escapes so `\*` never looks like emphasis.
        let (escaped, stash) = protectEscapes(line)
        line = escaped

        // 2. Footnote markers are silent.
        line = replacePatterns(line, pattern: #"\[\^[^\]]+\]"#, with: "")

        // 3. Images → alt text (inline and reference forms).
        line = replaceMatches(in: line, pattern: #"!\[([^\]]*)\](?:\([^)]*\)|\[([^\]]*)\])"#) { m, ns in
            ns.substring(with: m.range(at: 1))
        }

        // 4. Links → label (inline and reference forms). An UNRESOLVED
        // reference link also speaks its label — the raw `[label][key]`
        // form reads as bracket soup and made the spoken text drift from
        // what a reader expects (v1.5 speakability fix).
        line = replaceMatches(in: line, pattern: #"(?<!!)\[([^\]]+)\](?:\([^)]*\)|\[([^\]]*)\])"#) { m, ns in
            ns.substring(with: m.range(at: 1))
        }

        // 5. Autolinks → bare URL.
        line = replacePatterns(line, pattern: #"<((?:https?://|mailto:)[^>\s]+)>"#, with: "$1")
        line = replacePatterns(line, pattern: #"<([A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})>"#, with: "$1")

        // 6. Code spans → content.
        line = replacePatterns(line, pattern: #"`([^`]+)`"#, with: "$1")

        // 7. Emphasis markers (loop until stable, bounded).
        for _ in 0..<6 {
            var next = line
            for rule in emphasisRules {
                next = replacePatterns(next, pattern: rule.pattern, with: rule.template)
            }
            if next == line { break }
            line = next
        }

        // 8. HTML: <br> becomes a line break; other tags vanish.
        line = replacePatterns(line, pattern: #"<br\s*/?>"#, with: "\n", options: [.caseInsensitive])
        line = replacePatterns(line, pattern: #"</?[A-Za-z][^>]*>"#, with: "")

        // 9. Restore escapes.
        return restoreEscapes(line, stash: stash)
    }

    private static let emphasisRules: [(pattern: String, template: String)] = [
        (#"\*\*\*([^*]+)\*\*\*"#, "$1"),
        (#"\*\*([^*]+)\*\*"#, "$1"),
        (#"__([^_]+)__"#, "$1"),
        (#"(?<![*\w])\*([^*\s][^*]*)\*(?!\*)"#, "$1"),
        (#"(?<![\w_])_([^_\s][^_]*)_(?![\w_])"#, "$1"),
        (#"~~([^~]+)~~"#, "$1"),
    ]

    private static let asciiPunctuation: Set<Character> =
        Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")

    /// `\X` → invisible sentinel + index, so escaped markers can't be
    /// mistaken for syntax by later passes. Sentinels are restored after.
    private static func protectEscapes(_ line: String) -> (line: String, stash: [String]) {
        guard line.contains("\\") else { return (line, []) }
        var stash: [String] = []
        var out = ""
        out.reserveCapacity(line.count)
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if character == "\\" {
                let next = line.index(after: index)
                if next < line.endIndex, asciiPunctuation.contains(line[next]) {
                    stash.append(String(line[next]))
                    out += "\u{1}"
                    out += String(stash.count - 1)
                    index = line.index(after: next)
                    continue
                }
            }
            out.append(character)
            index = line.index(after: index)
        }
        return (out, stash)
    }

    private static func restoreEscapes(_ line: String, stash: [String]) -> String {
        guard !stash.isEmpty, line.contains("\u{1}") else { return line }
        var out = ""
        var index = line.startIndex
        while index < line.endIndex {
            if line[index] == "\u{1}" {
                var digits = ""
                var scan = line.index(after: index)
                while scan < line.endIndex, line[scan].isASCII, line[scan].isNumber {
                    digits.append(line[scan])
                    scan = line.index(after: scan)
                }
                if let n = Int(digits), n < stash.count {
                    out += stash[n]
                    index = scan
                    continue
                }
            }
            out.append(line[index])
            index = line.index(after: index)
        }
        return out
    }

    // MARK: - Maths protection (the AST path)

    /// Sentinel pair wrapping a maths region while cmark parses. Private-use
    /// characters: cmark treats them as plain text and has no syntax for
    /// them, so what sits between them arrives at the span collector
    /// byte-for-byte.
    private static let mathGuardOpen = "\u{E000}"
    private static let mathGuardClose = "\u{E001}"

    /// Hides maths regions from the markdown parser.
    ///
    /// cmark is spec-correct and that is the problem: it de-escapes LaTeX
    /// (`\$45\%$` arrives as `$45%$`, so the `\%` the maths reader needs is
    /// gone before the gate runs), and an intraword `*` is an EMPHASIS
    /// marker — `$2*3$` loses its multiplication to `<em>` — while a
    /// formula beside or inside `**bold**`/`*italic*` can come apart at the
    /// `$`s. Each region becomes one sentinel token that cmark cannot
    /// restructure; `restoreMath` swaps the ORIGINAL source back at every
    /// point the AST's raw text is read, so what counts as maths is still
    /// decided in exactly one place (the gate that runs after the restore).
    ///
    /// Pairing mirrors `MathNotation.segments` (per line, `$$` before `$`,
    /// `\$` never opens or closes), and regions whose shape the gate would
    /// refuse anyway (edge whitespace, digits-only bodies) are left alone so
    /// a note about prices reaches the parser byte-for-byte unchanged.
    static func protectMath(_ markdown: String) -> String {
        guard markdown.contains("$") else { return markdown }
        var fenceChar: Character? = nil
        var protectedLines: [String] = []
        for line in normalize(markdown).components(separatedBy: "\n") {
            // Inside a fence everything is verbatim — but the tracker here
            // is best-effort (an indented fence would slip past it), so
            // CodeBlock reads restore too. Protection can only ever restore
            // to exactly what the author typed.
            if let info = fenceInfo(line) {
                if fenceChar == nil {
                    fenceChar = info.char
                } else if info.char == fenceChar, info.canClose {
                    fenceChar = nil
                }
                protectedLines.append(line)
                continue
            }
            guard fenceChar == nil else {
                protectedLines.append(line)
                continue
            }
            protectedLines.append(protectMathLine(line))
        }
        return protectedLines.joined(separator: "\n")
    }

    /// One line: every maths region becomes one sentinel token carrying the
    /// region VERBATIM (self-contained — the restore needs no side table).
    private static func protectMathLine(_ line: String) -> String {
        var out = ""
        out.reserveCapacity(line.count)
        var index = line.startIndex
        while index < line.endIndex {
            let rest = line[index...]
            // `$$…$$` — display maths, no content gate (the gate after the
            // restore trims and parses before accepting).
            if rest.hasPrefix("$$"),
               let close = line.range(of: "$$", range: line.index(index, offsetBy: 2)..<line.endIndex) {
                out += guardToken(line[index..<close.upperBound])
                index = close.upperBound
                continue
            }
            // `$…$` — inline maths.
            if line[index] == "$" {
                let afterOpen = line.index(after: index)
                if afterOpen < line.endIndex,
                   let close = MathNotation.unescapedDollar(in: line, from: afterOpen, before: line.endIndex) {
                    let body = line[afterOpen..<close]
                    // The prose shapes: prices and numbers, or prose with
                    // edge whitespace, stay unprotected.
                    let isMoney = !body.isEmpty && body.allSatisfy { $0.isNumber || $0 == "," || $0 == "." }
                    let isProse = body.isEmpty || body.hasPrefix(" ") || body.hasSuffix(" ")
                    if !isMoney, !isProse, !body.contains(mathGuardOpen), !body.contains(mathGuardClose) {
                        out += guardToken(line[index..<line.index(after: close)])
                        index = line.index(after: close)
                        continue
                    }
                }
            }
            out.append(line[index])
            index = line.index(after: index)
        }
        return out
    }

    /// The sentinel token for one maths region. A region that itself
    /// contains a sentinel (someone literally typed U+E000) is refused by
    /// the caller — tokens must stay unambiguous.
    private static func guardToken(_ region: Substring) -> String {
        mathGuardOpen + region + mathGuardClose
    }

    /// Swaps every maths token back to the source it stood in for. Applied
    /// at every point raw AST text becomes content — text nodes, code spans
    /// and blocks, link/image targets — including the paths that should
    /// never contain a token, so a token that leaked somewhere unexpected
    /// can only ever restore to exactly what the author typed.
    static func restoreMath(_ text: String) -> String {
        guard text.contains(mathGuardOpen) else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index...].hasPrefix(mathGuardOpen),
               let close = text.range(of: mathGuardClose, range: text.index(after: index)..<text.endIndex) {
                out += text[text.index(after: index)..<close.lowerBound]
                index = close.upperBound
                continue
            }
            out.append(text[index])
            index = text.index(after: index)
        }
        return out
    }

    // MARK: - Blocks (reading view) — the GFM AST

    /// Parses `markdown` with cmark-gfm and maps the AST onto the reading
    /// view's block model.
    public static func blocks(_ markdown: String) -> [MarkdownBlock] {
        // The AST parser handles \r\n itself; normalize anyway so the
        // plain-text joiners here never meet a stray \r. Maths goes in
        // behind sentinel tokens (see protectMath) — cmark would otherwise
        // eat the LaTeX escapes and the intraword `*`s the formulas need.
        let document = Document(parsing: protectMath(normalize(markdown)))
        var result: [MarkdownBlock] = []
        for child in document.children {
            appendBlock(child, to: &result)
        }
        return result
    }

    /// The formula of a paragraph that holds NOTHING but a display formula.
    ///
    /// `$$…$$` on its own line is a formula, not prose — it gets its own
    /// centred block. A paragraph that mixes prose and a formula stays a
    /// paragraph, because the reader wrote it that way.
    private static func standaloneMath(_ spans: [StyledSpan]) -> (display: String, spoken: String)? {
        let maths = spans.filter(\.isMath)
        guard maths.count == 1, maths[0].math?.isDisplay == true else { return nil }
        // Only prose whitespace may surround it.
        let prose = spans.filter { !$0.isMath }.map(\.text).joined()
        guard prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let formula = maths[0].math else { return nil }
        return (formula.display, formula.spoken)
    }

    private static func appendBlock(_ node: any Markup, to result: inout [MarkdownBlock]) {
        switch node {
        case let heading as Heading:
            let spans = spans(of: heading.children)
            result.append(.heading(
                level: heading.level,
                text: spans.map(\.text).joined(),
                spans: spans
            ))

        case let paragraph as Paragraph:
            appendParagraph(spans(of: paragraph.children), to: &result)

        case let list as OrderedList:
            result.append(.orderedList(
                items: listItems(of: list),
                start: max(1, Int(list.startIndex))
            ))

        case let list as UnorderedList:
            result.append(.bulletList(items: listItems(of: list)))

        case let quote as BlockQuote:
            // One source paragraph per line, WITH its spans — bold inside a
            // blockquote stays bold on screen (the sample notes are full of
            // emphasized blockquote leads).
            var lines: [String] = []
            var quoteSpans: [StyledSpan] = []
            flattenQuote(quote, into: &lines, spans: &quoteSpans)
            if !lines.isEmpty {
                result.append(.quote(lines.joined(separator: "\n"), spans: quoteSpans))
            }

        case let code as CodeBlock:
            // The fence's own trailing newline is structure, not content.
            // Restored like every other raw read: a token that slipped past
            // the fence tracker must come back as the author's bytes.
            result.append(.code(language: code.language, text: codeText(code.code)))

        case is ThematicBreak:
            result.append(.divider)

        case is Table:
            if let parsed = tableSpans(from: node) {
                result.append(.table(headers: parsed.headers, rows: parsed.rows))
            }

        case is HTMLBlock:
            // Raw HTML is READ, not skipped. cmark hands a pasted `<div>`,
            // `<table>` or `<p>…</p>` over as one opaque string, and
            // dropping it is how a "highly formatted" note lost whole
            // passages. The fragment walker turns it back into blocks.
            if let html = node as? HTMLBlock {
                result.append(contentsOf: htmlFragmentBlocks(restoreMath(html.rawHTML)))
            }

        default:
            // Anything unmodelled (definitions, directives) contributes its
            // plain text as a paragraph rather than vanishing.
            let text = plainInlineText(of: node.children)
            if !text.isEmpty {
                result.append(.paragraph(text: text, spans: [.plain(text)]))
            }
        }
    }

    /// A paragraph's spans as a block: a paragraph that is exactly one image
    /// renders as an image block (the alt text is not body copy), a paragraph
    /// holding one display formula and nothing else is a formula block, and
    /// everything else is prose.
    static func appendParagraph(_ spans: [StyledSpan], to result: inout [MarkdownBlock]) {
        let images = spans.filter(\.isImage)
        if images.count == 1, spans.count == 1,
           let alt = images[0].imageAlt, let url = images[0].imageURL {
            result.append(.image(alt: alt, url: url))
        } else if let formula = standaloneMath(spans) {
            // A paragraph holding ONE `$$…$$` formula and nothing else
            // is a display formula — its own centred line, not prose
            // with a formula in it.
            result.append(.math(display: formula.display, spoken: formula.spoken))
        } else if !spans.isEmpty {
            result.append(.paragraph(text: spans.map(\.text).joined(), spans: spans))
        }
    }

    private struct ParsedTable {
        var headers: [[StyledSpan]]
        var rows: [[[StyledSpan]]]
    }

    /// One span list per cell — each cell is a header or body CELL, and its
    /// own emphasis (a bold term in a table) rides along.
    private static func tableSpans(from node: any Markup) -> ParsedTable? {
        guard let table = node as? Table else { return nil }
        let head = table.head.children.compactMap { $0 as? Table.Cell }
            .map { spans(of: $0.children) }
        let rows: [[[StyledSpan]]] = table.body.children.compactMap { row in
            guard let row = row as? Table.Row else { return nil }
            return row.children.compactMap { $0 as? Table.Cell }
                .map { spans(of: $0.children) }
        }
        guard !head.isEmpty else { return nil }
        return ParsedTable(headers: head, rows: rows)
    }

    /// One `ListItem` per AST item, nested lists flattened to deeper levels
    /// (the preview indents by `level`). A task marker is the item's first
    /// inline child when the item is a GFM task.
    private static func listItems(of list: any Markup) -> [ListItem] {
        var items: [ListItem] = []
        for child in list.children {
            // `Markdown.ListItem`: the AST node (our own `ListItem` wins the
            // unqualified name inside this file).
            guard let item = child as? Markdown.ListItem else { continue }
            flattenListItem(item, level: 0, into: &items)
        }
        return items
    }

    private static func flattenListItem(_ item: Markdown.ListItem, level: Int, into items: inout [ListItem]) {
        // The GFM checkbox is a property of the list item itself in this
        // parser — no marker node to strip from the paragraph.
        let isTask = item.checkbox != nil
        let isDone = item.checkbox == .checked

        var textParts: [String] = []
        var itemSpans: [StyledSpan] = []

        func flush() {
            let text = textParts.joined()
            if !text.isEmpty || isTask {
                items.append(ListItem(
                    level: level, text: text,
                    isTask: isTask, isDone: isDone, spans: itemSpans
                ))
            }
            textParts = []
            itemSpans = []
        }

        /// One more line on the item. The preview draws `lineSpans`, never
        /// `textParts` — a line appended to the text alone is a line the
        /// reader never sees.
        func appendLine(_ text: String, _ lineSpans: [StyledSpan]) {
            guard !text.isEmpty else { return }
            if !textParts.isEmpty {
                textParts.append("\n")
                itemSpans.append(StyledSpan(text: "\n"))
            }
            textParts.append(text)
            itemSpans.append(contentsOf: lineSpans)
        }

        for child in item.children {
            switch child {
            case let paragraph as Paragraph:
                let childSpans = spans(of: paragraph.children)
                appendLine(childSpans.map(\.text).joined(), childSpans)
            case let subList as UnorderedList:
                flush()
                flattenSubList(subList, level: level + 1, into: &items)
            case let subList as OrderedList:
                flush()
                flattenSubList(subList, level: level + 1, into: &items)
            case let code as CodeBlock:
                let body = codeText(code.code)
                appendLine(body, [StyledSpan(text: body, code: true)])
            default:
                // Any other block child — a quote, a heading, a table, raw
                // HTML — is folded line by line, text AND spans. It used to
                // contribute its flattened words to the text and nothing to
                // the spans, and the paragraphs inside ran together without
                // so much as a space.
                var inner: [MarkdownBlock] = []
                appendBlock(child, to: &inner)
                for line in inner.flatMap(displayLines(of:)) {
                    appendLine(line.text, line.spans)
                }
            }
        }
        flush()
    }

    private static func flattenSubList(_ list: any Markup, level: Int, into items: inout [ListItem]) {
        for child in list.children {
            guard let item = child as? Markdown.ListItem else { continue }
            flattenListItem(item, level: level, into: &items)
        }
    }

    private static func flattenQuote(_ quote: BlockQuote, into lines: inout [String], spans out: inout [StyledSpan]) {
        func appendLine(_ text: String, _ lineSpans: [StyledSpan]) {
            guard !text.isEmpty else { return }
            if !lines.isEmpty { out.append(StyledSpan(text: "\n")) }
            lines.append(text)
            out.append(contentsOf: lineSpans)
        }
        for child in quote.children {
            switch child {
            case let paragraph as Paragraph:
                let paragraphSpans = spans(of: paragraph.children)
                appendLine(paragraphSpans.map(\.text).joined(), paragraphSpans)
            case let nested as BlockQuote:
                flattenQuote(nested, into: &lines, spans: &out)
            case let code as CodeBlock:
                let body = codeText(code.code)
                appendLine(body, [StyledSpan(text: body, code: true)])
            default:
                // A list, a table, raw HTML inside the quote: folded in line
                // by line, text AND spans. The words used to land in `lines`
                // with nothing in `spans` — the only thing the preview
                // draws — and nested items were glued into one run
                // ("first pointsecond point").
                var inner: [MarkdownBlock] = []
                appendBlock(child, to: &inner)
                for line in inner.flatMap(displayLines(of:)) {
                    appendLine(line.text, line.spans)
                }
            }
        }
    }

    // MARK: - Inline spans (the AST walk)

    /// The inline style in force at one point of the walk.
    ///
    /// Two sources. The AST's own containers carry theirs (`**bold**` is a
    /// `Strong` node the walk descends into), but a raw HTML style tag does
    /// not: `<b>` is an `InlineHTML` leaf with no container around what it
    /// styles, so the style it opens has to be REMEMBERED until its closing
    /// tag turns up further along the same block.
    struct InlineStyle: Equatable {
        var bold = false
        var italic = false
        var strike = false
        var code = false
        var link: String? = nil

        /// A fresh span wearing exactly this style.
        func span(_ text: String) -> StyledSpan {
            StyledSpan(text: text, bold: bold, italic: italic, code: code, strike: strike, linkURL: link)
        }

        /// This style laid over a span that came from an AST container: the
        /// container's own flags stay set, and the link applies where the
        /// span has none of its own.
        func applied(to span: StyledSpan) -> StyledSpan {
            var out = span
            out.bold = out.bold || bold
            out.italic = out.italic || italic
            out.strike = out.strike || strike
            out.code = out.code || code
            if out.linkURL == nil { out.linkURL = link }
            return out
        }
    }

    /// The inline children of one block, as styled spans. Containers recurse
    /// with their flags set; breaks become newlines; an image becomes an
    /// image span the display layer lifts out.
    ///
    /// Text runs are SPLIT on maths: a paragraph reading "the rate is $r$"
    /// arrives as three spans — "the rate is ", the formula, and "" — so the
    /// display layer can typeset the formula differently from the prose
    /// around it, and the speech layer can say "the rate is r" instead of
    /// "the rate is dollar r dollar".
    static func spans<S: Sequence>(
        of children: S,
        style: InlineStyle = InlineStyle()
    ) -> [StyledSpan] where S.Element == any Markup {
        var out: [StyledSpan] = []
        collectSpans(children, style: style, into: &out)
        // Drop empty text spans except images (an empty alt is legal).
        return cleaned(out.filter { $0.isImage || !$0.text.isEmpty })
    }

    /// Merge neighbouring text spans that carry the same styling.
    ///
    /// Two adjacent plain spans are ONE piece of prose to every consumer —
    /// the preview composes them into one Text, the speech path joins them.
    /// Merging them means a construct that lives inside a span (an
    /// unresolved reference link) can be rewritten later without the
    /// rewrite being cut in half by a span boundary.
    ///
    /// Maths and image spans are never merged: a formula is its own unit,
    /// and an image is its own block.
    static func mergeAdjacent(_ spans: [StyledSpan]) -> [StyledSpan] {
        var out: [StyledSpan] = []
        for span in spans {
            if var last = out.last,
               last.imageAlt == nil, last.imageURL == nil, last.math == nil,
               span.imageAlt == nil, span.imageURL == nil, span.math == nil,
               last.bold == span.bold, last.italic == span.italic,
               last.code == span.code, last.strike == span.strike,
               last.linkURL == span.linkURL, last.spokenOverride == span.spokenOverride {
                last.text += span.text
                out[out.count - 1] = last
                continue
            }
            out.append(span)
        }
        return out
    }

    /// A span list with its empty text spans dropped and its neighbours
    /// merged — the form every consumer wants.
    static func cleaned(_ spans: [StyledSpan]) -> [StyledSpan] {
        mergeAdjacent(spans.filter { $0.isImage || !$0.text.isEmpty })
    }

    /// A text run split into prose and maths spans.
    ///
    /// The split happens HERE rather than in the display layer because the
    /// SPOKEN text has to be built from the same split: a maths span knows
    /// both its glyphs and its words, so the speech path never has to guess
    /// what `β` should be called.
    ///
    /// A run inside inline code or a link keeps its literal text — code
    /// spans are verbatim by definition, and a formula inside a link label
    /// is a link label.
    static func splitMath(
        _ text: String,
        bold: Bool,
        italic: Bool,
        strike: Bool
    ) -> [StyledSpan] {
        let line = MathNotation.segments(in: text)
        guard line.parts.contains(where: { if case .math = $0 { return true } else { return false } })
        else {
            return [StyledSpan(text: text, bold: bold, italic: italic, code: false, strike: strike)]
        }
        var out: [StyledSpan] = []
        for part in line.parts {
            switch part {
            case .text(let plain):
                if !plain.isEmpty {
                    out.append(StyledSpan(
                        text: plain, bold: bold, italic: italic,
                        code: false, strike: strike
                    ))
                }
            case .math(let segment):
                // A DISPLAY formula (`$$…$$`) inside a paragraph is still a
                // paragraph here — the block splitter promotes it to its own
                // line when it is the only thing in the paragraph.
                out.append(StyledSpan(
                    text: segment.display, bold: bold, italic: italic,
                    code: false, strike: strike,
                    math: segment
                ))
            }
        }
        return out
    }

    static func collectSpans<S: Sequence>(
        _ children: S,
        style base: InlineStyle,
        into out: inout [StyledSpan]
    ) where S.Element == any Markup {
        // A style tag changes the style for everything that follows it in
        // THIS sequence, so the walk carries it along.
        var style = base
        for child in children {
            switch child {
            case let text as Text:
                // A maths token restores BEFORE the maths gate runs: the
                // gate must see the source the author typed, not cmark's
                // de-escaped rewrite of it.
                let pieces = splitMath(restoreMath(text.string), bold: false, italic: false, strike: false)
                out.append(contentsOf: pieces.map(style.applied))

            case let strong as Strong:
                var inner = style
                inner.bold = true
                collectSpans(strong.children, style: inner, into: &out)

            case let emphasis as Emphasis:
                var inner = style
                inner.italic = true
                collectSpans(emphasis.children, style: inner, into: &out)

            case let code as InlineCode:
                // Code is verbatim by definition — the restore gives back
                // exactly what was between the backticks.
                var span = style.span(restoreMath(code.code))
                span.code = true
                out.append(span)

            case let strikeNode as Strikethrough:
                var inner = style
                inner.strike = true
                collectSpans(strikeNode.children, style: inner, into: &out)

            case let link as Markdown.Link:
                // The destination restored like any other raw AST text: a
                // maths token that ended up inside a URL (rare, but a
                // `$…$`-shaped path would do it) must become that URL back.
                let destination = restoreMath(link.destination ?? "")
                // EVERY span of the label keeps its own shape and gains the
                // link. A label with more than one span used to be flattened
                // into one plain string — a `[![alt](pic.png)](url)` lost
                // its picture, `**[bold and plain](url)**` lost its emphasis
                // and its bold.
                for span in spans(of: link.children) {
                    var linked = style.applied(to: span)
                    linked.linkURL = destination
                    out.append(linked)
                }

            case let image as Markdown.Image:
                let alt = plainInlineText(of: image.children)
                out.append(StyledSpan(
                    text: alt,
                    bold: style.bold, italic: style.italic, code: false, strike: style.strike,
                    linkURL: style.link, imageAlt: alt,
                    imageURL: restoreMath(image.source ?? "")
                ))

            case is SoftBreak, is LineBreak:
                // Notes semantics: the author pressed return, so a line
                // break it is (GFM would render a space). One is enough:
                // `line<br>` followed by the source's own newline is ONE
                // break in a browser, and two of them here opened a blank
                // line between every line of a `<br>`-separated note.
                if out.last?.text.hasSuffix("\n") != true {
                    out.append(StyledSpan(text: "\n"))
                }

            case let html as InlineHTML:
                // Raw inline tags are READ, not skipped — see
                // `inlineHTMLAction`.
                switch inlineHTMLAction(html.rawHTML, style: &style) {
                case .newline:
                    if out.last?.text.hasSuffix("\n") != true {
                        out.append(StyledSpan(text: "\n"))
                    }
                case .image(let alt, let url):
                    out.append(StyledSpan(
                        text: alt,
                        bold: style.bold, italic: style.italic, code: false, strike: style.strike,
                        linkURL: style.link, imageAlt: alt, imageURL: url
                    ))
                case .none:
                    break
                }

            default:
                // Unknown inline container: descend with the current style
                // so nothing inside is lost.
                collectSpans(child.children, style: style, into: &out)
            }
        }
    }

    /// What one raw inline tag does to the walk.
    private enum InlineHTMLAction {
        case newline
        case image(alt: String, url: String)
        case none
    }

    /// A raw inline tag, read instead of skipped.
    ///
    /// `<br>` is a line break the author typed — dropped, the words either
    /// side of it ran together ("first pointsecond point"). `<img>` is a
    /// picture with alt text — dropped, the alt text went with it. And the
    /// style tags open and close the style for the rest of the block, so
    /// `<b>lead</b> body` shows a bold lead. Anything else (`<span>`,
    /// `<sup>`, an anchor, a comment) is transparent: its tag is not
    /// content, its text is.
    private static func inlineHTMLAction(_ raw: String, style: inout InlineStyle) -> InlineHTMLAction {
        guard let tag = parseHTMLTag(raw) else { return .none }
        switch tag.name {
        case "br":
            return .newline
        case "img":
            guard let source = tag.attributes["src"], !source.isEmpty else { return .none }
            return .image(alt: tag.attributes["alt"] ?? "", url: restoreMath(source))
        case "b", "strong":
            style.bold = !tag.isClosing
        case "i", "em":
            style.italic = !tag.isClosing
        case "s", "strike", "del":
            style.strike = !tag.isClosing
        case "code", "tt", "kbd", "samp":
            style.code = !tag.isClosing
        case "a":
            if tag.isClosing {
                style.link = nil
            } else {
                style.link = tag.attributes["href"].flatMap { $0.isEmpty ? nil : restoreMath($0) }
            }
        default:
            break
        }
        return .none
    }

    /// The plain text of inline children — for contexts that want one string
    /// (table cells, image alt, fallbacks).
    static func plainInlineText<S: Sequence>(of children: S) -> String where S.Element == any Markup {
        spans(of: children).map(\.text).joined()
    }

    // MARK: - Inline runs (preview) — same AST, the InlineRun shape

    /// Splits a line into text / image / link runs via the AST. E.g. "See
    /// ![x](a.png) and [docs](https://d.com)" → text, image, text, link,
    /// text.
    public static func inlineRuns(_ line: String, references: [String: LinkReference] = [:]) -> [InlineRun] {
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let spans = spans(of: Array(Document(parsing: protectMath(normalize(line))).children))
        let runs = runs(from: spans)
        return runs.isEmpty ? [.text(line, bold: false, italic: false, code: false, strike: false)] : runs
    }

    /// Runs straight from spans the caller already holds — paragraph blocks
    /// carry theirs from the document parse. Re-parsing the paragraph's PLAIN
    /// text (the old preview path) cannot recover images: flattening replaced
    /// the `![…](…)` marker with the alt text, so an inline image vanished
    /// from every paragraph that was not exactly one image.
    public static func runs(from spans: [StyledSpan]) -> [InlineRun] {
        var runs: [InlineRun] = []
        for span in spans {
            if let alt = span.imageAlt, let url = span.imageURL {
                if !url.isEmpty { runs.append(.image(alt: alt, url: url)) }
                else if !span.text.isEmpty {
                    runs.append(.text(span.text, bold: span.bold, italic: span.italic,
                                      code: span.code, strike: span.strike))
                }
            } else if let formula = span.math {
                // A formula is its own run — the preview typesets it apart
                // from the prose around it.
                runs.append(.math(display: formula.display, spoken: formula.spoken))
            } else if let url = span.linkURL, !url.isEmpty {
                runs.append(.link(label: span.text, url: url))
            } else if !span.text.isEmpty {
                runs.append(.text(span.text, bold: span.bold, italic: span.italic,
                                  code: span.code, strike: span.strike))
            }
        }
        return runs
    }

    // MARK: - Cutting spans

    /// The part of `spans` that covers the UTF-16 `range`, every kept span
    /// still wearing its style.
    ///
    /// The reading view cuts a paragraph too tall for one text view at
    /// sentence boundaries — offsets into the paragraph's text — and this is
    /// how a cut lands on the SPANS: the spans a piece straddles are sliced
    /// (on scalar boundaries, so an emoji or a combining mark is never cut
    /// in half), and a maths span or an image is kept whole in the piece it
    /// STARTS in — never duplicated, never halved, because half a formula is
    /// not a formula.
    public static func subspans(_ spans: [StyledSpan], range: NSRange) -> [StyledSpan] {
        guard range.location != NSNotFound, range.length > 0, range.location >= 0 else { return [] }
        let rangeEnd = NSMaxRange(range)
        var out: [StyledSpan] = []
        var cursor = 0
        for span in spans {
            let start = cursor
            let units = Array(span.text.utf16)
            let end = start + units.count
            cursor = end
            // Overlap test: `range.location..<rangeEnd` against this span.
            guard end > range.location, start < rangeEnd else { continue }
            if span.isImage || span.isMath {
                // It belongs to the piece it STARTS in. A range that opens
                // inside one is a cut the sentence walk made through a
                // formula: the whole formula stays with the text before it.
                if start >= range.location { out.append(span) }
                continue
            }
            let from = Self.scalarBoundary(max(range.location, start) - start, in: units, atStart: true)
            let to = Self.scalarBoundary(min(rangeEnd, end) - start, in: units, atStart: false)
            guard to > from else { continue }
            var piece = span
            piece.text = String(decoding: units[from..<to], as: UTF16.self)
            out.append(piece)
        }
        return cleaned(out)
    }

    /// `index` moved off the middle of a surrogate pair, if it sat on one.
    /// An offset that opens a slice steps back to the pair's high surrogate;
    /// one that closes a slice steps back off a dangling high surrogate.
    private static func scalarBoundary(_ index: Int, in units: [UInt16], atStart: Bool) -> Int {
        guard index > 0, index < units.count else { return index }
        let isLead = { (unit: UInt16) in unit >= 0xD800 && unit <= 0xDBFF }
        let isTrail = { (unit: UInt16) in unit >= 0xDC00 && unit <= 0xDFFF }
        if atStart {
            return isTrail(units[index]) ? index - 1 : index
        }
        return isLead(units[index - 1]) ? index - 1 : index
    }

    // MARK: - Reference definitions

    /// Scans the document for `[label]: url "title"` lines (fence-aware,
    /// footnote `[^…]` labels excluded). Keys are lowercased labels.
    public static func linkReferences(in markdown: String) -> [String: LinkReference] {
        var map: [String: LinkReference] = [:]
        guard let rx = rx(#"^[ \t]{0,3}\[([^\]^][^\]]*)\]:[ \t]*(?:<([^<>]+)>|(\S+))(?:[ \t]+(?:"([^"]*)"|'([^']*)'|\(([^)]*)\)))?[ \t]*$"#) else { return map }
        var fenceChar: Character? = nil
        for rawLine in normalize(markdown).components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if let info = fenceInfo(line) {
                if fenceChar == nil { fenceChar = info.char }
                else if info.char == fenceChar, info.canClose { fenceChar = nil }
                continue
            }
            guard fenceChar == nil,
                  let m = rx.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            else { continue }
            let ns = line as NSString
            func group(_ index: Int) -> String? {
                let r = m.range(at: index)
                return r.location != NSNotFound && r.length > 0 ? ns.substring(with: r) : nil
            }
            let label = ns.substring(with: m.range(at: 1))
            let url = group(2) ?? group(3) ?? ""
            guard !url.isEmpty else { continue }
            map[label.lowercased()] = LinkReference(label: label, url: url, title: group(4) ?? group(5) ?? group(6))
        }
        return map
    }

    // MARK: - Token scanners (editing layer)

    /// Every link (inline, reference, resolved) as (label, url, range-in-markdown).
    public static func linkTargets(in markdown: String) -> [(label: String, url: String, range: Range<String.Index>)] {
        var results: [(String, String, Range<String.Index>)] = []
        guard let rx = rx(#"(?<!!)\[([^\]]+)\](?:\(([^)]*)\)|\[([^\]]*)\])"#) else { return [] }
        let refs = linkReferences(in: markdown)
        let ns = markdown as NSString
        rx.enumerateMatches(in: markdown, options: [], range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match else { return }
            let label = ns.substring(with: match.range(at: 1))
            var url = ""
            if match.range(at: 2).location != NSNotFound {
                url = cleanURL(ns.substring(with: match.range(at: 2)))
            } else if match.range(at: 3).location != NSNotFound {
                let ref = ns.substring(with: match.range(at: 3))
                url = refs[(ref.isEmpty ? label : ref).lowercased()]?.url ?? ""
            }
            guard !url.isEmpty, let swiftRange = Range(match.range, in: markdown) else { return }
            results.append((label, url, swiftRange))
        }
        return results
    }

    /// Every image token (inline and reference, resolved) as (alt, url, range).
    public static func imageTokens(in markdown: String) -> [(alt: String, url: String, range: Range<String.Index>)] {
        var results: [(String, String, Range<String.Index>)] = []
        guard let rx = rx(#"!\[([^\]]*)\](?:\(([^)]*)\)|\[([^\]]*)\])"#) else { return [] }
        let refs = linkReferences(in: markdown)
        let ns = markdown as NSString
        rx.enumerateMatches(in: markdown, options: [], range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match else { return }
            let alt = ns.substring(with: match.range(at: 1))
            var url = ""
            if match.range(at: 2).location != NSNotFound {
                url = cleanURL(ns.substring(with: match.range(at: 2)))
            } else if match.range(at: 3).location != NSNotFound {
                let ref = ns.substring(with: match.range(at: 3))
                url = refs[(ref.isEmpty ? alt : ref).lowercased()]?.url ?? ""
            }
            guard !url.isEmpty, let swiftRange = Range(match.range, in: markdown) else { return }
            results.append((alt, url, swiftRange))
        }
        return results
    }

    // MARK: - Line-level helpers (the editing layer's fence scan)

    private static func fenceInfo(_ line: String) -> (char: Character, length: Int, info: String, canClose: Bool)? {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        var count = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == first {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let rest = String(line[idx...])
        let info = rest.trimmingCharacters(in: .whitespaces)
        return (first, count, info, canClose: info.isEmpty)
    }

    /// `raw` is the `(...)` part of a link/image: trims whitespace, drops a
    /// trailing `"title"`, unwraps `<…>`.
    private static func cleanURL(_ raw: String) -> String {
        var url = raw.trimmingCharacters(in: .whitespaces)
        if let quote = url.firstIndex(of: "\"") {
            url = String(url[..<quote]).trimmingCharacters(in: .whitespaces)
        }
        if url.hasPrefix("<"), url.hasSuffix(">"), url.count >= 2 {
            url = String(url.dropFirst().dropLast())
        }
        return url
    }
}
