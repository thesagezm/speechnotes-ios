HANDOFF — SpeechNotes iOS: website import rewrite + "speak from here" in books + NOTE EDITING
Repo: /home/sagestation/code/speechnotes-ios · branch batch-c-d-session · remote
github.com/thesagezm/speechnotes-ios (gh authenticated as thesagezm) · today 2026-12-03.

READ FIRST: the previous round's handoff is HANDOFF-web-import-and-book-speech.md (committed
1902eea). It holds the full diagnosis for items 4 and 5 — the evidence, the file targets, the
research that is already done. THIS file is the delta: what this session changed, what it
started, and what is left. Do not re-derive the old diagnosis; read it, then read this.

STATE OF THE TREE (as of this handoff):
  committed:  1902eea docs: the handoff prompt for the import rewrite and the book speech menu
              9a8aece PROGRESS_LOG: the Nelson TOC fixes [ci skip]
              f299f49 fix(epub): the Nelson TOC fixes
              329c805 PROGRESS_LOG: the markdown preview collapsed [ci skip]
              72fd91a fix(preview): one paragraph per block
  UNCOMMITTED (this session's work — commit it, do not lose it):
              M App/Sources/Views/MarkdownEditorView.swift     (item 6)
              M App/Sources/Views/MarkdownProseTextView.swift  (item 6)
              M App/Sources/Views/NoteEditorView.swift         (item 6)
              ?? Packages/SpeechLogic/Sources/SpeechLogic/FeedParser.swift  (item 4, new)
  NOT PUSHED: origin/batch-c-d-session is still at 6f2eda6. Five commits are waiting to go.
  No CI run has been dispatched for this round.

The user asked for THREE things this round:
  (4) the website import rewrite (the big one — see the old handoff),
  (5) "speak from here" in books (all formats except audiobooks),
  (6) NEW: "there is difficulty when trying to edit a note… to start typing something one may
      need to click a number of times, make that smooth; the text selection as well fix that
      too."
Item 6 is DONE (code written, syntax-checked). Items 4 and 5 are NOT.

=====================================================================
ITEM 6 — NOTE EDITING + SELECTION: CODE WRITTEN, NEEDS REVIEW + COMMIT
=====================================================================
Diagnosis (from the code, no device needed — do not re-derive):
1. With markdown rendering on, a note opens in the READING view. A tap there only toggles the
   immersive chrome — it never starts typing. The only way in was a pencil glyph at 40 % opacity
   in the corner, so "tap, tap, tap" was the natural (wrong) instinct. THAT is the reported
   "one may need to click a number of times".
2. Nothing ever asked the UITextView for the keyboard when the user switched to edit mode, so a
   second tap into the text was always needed.
3. The nav-bar title TextField and the body editor could fight over the first responder.
4. A REAL selection bug: `MarkdownEditorView.updateUIView` wrote `uiView.text = text` and then
   restored the STALE pre-edit range (`let preserved = uiView.selectedRange`); the delegate
   reported that stale range straight back and overwrote the formatting bar's intended post-edit
   caret — "I select a word, tap Bold, and the selection is gone".
5. "Play from selection" VANISHED from the edit menu whenever the caret was at offset 0, the
   note was short (< 40 chars) or playback was running — the same "the option is missing"
   failure the ⋯ menu's "Play from caret" had already fixed.
6. A theme / reading-size change rebuilt the attributed string / font and dropped the selection.

What the code now does:
* MarkdownEditorView.swift
  - NEW `var focusRequest: Int = 0` (a TOKEN, not a Bool — the old Bool focus relay
    force-resigned on every re-render and caused "one letter per tap"). The coordinator honours
    a CHANGED token only: `claimKeyboard(_:attemptsLeft:)` waits for the view to be in a window
    (the editor is created in the same transaction that switches the surface, so
    `becomeFirstResponder` on a window-less view does nothing), then becomes first responder,
    parks the caret at the END of the note and scrolls it into view. It NEVER resigns.
  - NEW `var onFocusChanged: ((Bool) -> Void)?` + `textViewDidBeginEditing` /
    `textViewDidEndEditing`.
  - The selection round-trip is fixed: the coordinator keeps `lastReportedSelection` (what the
    text view last told us) and `isApplyingEdit` (a write in flight). `applyText(_:selection:to:)`
    writes the text and THEN the intended range, and the text view's own reports during the write
    are ignored; `applySelection(_:to:)` pushes down a selection that changed on the SwiftUI side;
    `wantedRange(in:)` / `clamp(_:to:)` keep every range inside the text. The user's own
    long-press always wins: a re-render that did not change the selection does not touch it.
  - The font change keeps the selection across the rebuild.
  - The edit menu ALWAYS carries "Play from selection", greyed out (UIAction `.disabled`) when it
    cannot run. Cut/Copy/Paste/Select All still come from `suggestedActions`.
* NoteEditorView.swift
  - `@State private var focusRequest = 0` + `private func focusEditor()` (bumps the token, makes
    the title field yield).
  - `@FocusState private var titleFocused: Bool` on the nav-bar title TextField
    (`.focused($titleFocused)`); the editor's `onFocusChanged` clears it, so the two fields never
    fight over the first responder.
  - The reading view's corner pencil is now a real "Edit" BUTTON (`editButtonLabel`: a capsule,
    material + hairline + shadow, flat paper on E-Ink). It switches to edit mode AND calls
    `focusEditor()` → one tap from reading to typing.
  - The ⋯ menu's "Edit note" does the same (`saveDraft()` + `focusEditor()`).
  - NEW `playFromSelectionOffset(at:)` — unlike the caret, a selection starting at offset 0 is a
    real choice, so the selection menu no longer punishes the reader for selecting the first line.
    The ⋯ menu's "Play from caret" keeps its own "the caret is at the top" rule.
* MarkdownProseTextView.swift
  - "Read from here" is ALWAYS in the reading view's selection menu, greyed when the selection
    cannot be mapped onto the speech text (same rule as the editor).
  - A document rebuild (theme change) keeps the selection instead of dropping it.

Verified: `swiftc -parse` on all three app files (see VERIFICATION) and the package gate green.
NOT verified: type-checking (no Swift toolchain for the app target) and anything that needs a
device. When you commit, describe these as the device-test items.

=====================================================================
ITEM 4 — THE WEBSITE IMPORT: ONE FILE STARTED, THE REST UNTOUCHED
=====================================================================
The full plan, the evidence and the research are in the OLD handoff (lines 25-99). Read it.
Summary of what must still happen:
  A. DELETE the paywall bypass entirely:
     - rm App/Sources/Services/PaywallBypass.swift, App/Resources/JS/bpc.en.user.js,
       App/Resources/JS/bpc_func.js.
     - From WebArticleService.swift: `Route.bypass`, `Options.allowBypass`, the whole bypass
       branch in `article(from:)`, `bypassResultWins` + its `PaywallHeuristics.bypassWins` call,
       `HeadlessArticlePass`'s `bypass` init param, the BPC user-script injection block, the
       "bpcFetch" script-message handler + its add/remove calls, `bypassSettleQuiet` /
       `bypassSettleCap`, and the GM-bridge methods (`userContentController(_:didReceive:)`,
       `deliverBridgeCallback`, `bridgeCallbackJS`).
     - KEEP `PaywallHeuristics` + its tests as a DIAGNOSTIC: when the page looks walled, the
       import says so ("this article looks paywalled; only what was public was captured")
       instead of silently pretending.
     - `WebArticle.Route.legacyStripped` goes too (the legacy stripper leaves the path).
  B. TIMINGS: request 20 → 15 s (both `config.timeoutIntervalForRequest` and the explicit
     `request.timeoutInterval`), settleQuiet 2.5 → 1.5 s, settleCap 20 → 10 s,
     extractionTimeout 15 → 8 s.
  C. The legacy regex stripper LEAVES the import path: `ImportService.legacyWebsiteText` must no
     longer be called by `NotesListView.importWebArticle` (line ~733) nor by
     `ImportService.websiteText(from:)` (line ~333). On total failure: a clear error, not a
     flattened blob (the current "saved the link instead" fallback can stay, but say so plainly).
  D. IMAGES: at import time, collect the image URLs out of the extracted markdown and download
     them WITH the article's Referer + the mobile-Safari UA, ~6 concurrently, 15 s each, capped
     at 60 images / 8 MB each, into `RemoteImageStore` (the URL-keyed disk cache).
     `RemoteImageStore.fetchCapped(_:maxBytes:)` needs an optional header set and an
     `allowHTTP` flag (project.yml already has NSAllowsArbitraryLoads=true; the https-only rule
     is self-imposed). The ordinary "image typed into a note" path stays https-only.
     The preview's prefetch then renders from cache — no referer-less 403s, and they survive a
     reopen offline.
  E. FEEDS → ONE NOTE (the new part). Every entry point (toolbar, clipboard, share extension,
     `speechnotes://import?url=`) funnels into `WebArticleService.article(from:)`, so the feed
     detection lives there: by content type (application/rss+xml, application/atom+xml,
     application/feed+json) or by sniffing the first bytes.
     A feed becomes ONE note: feed title, then per entry `## Title`, the date, and the body —
     the entry's HTML converted by the EXISTING `html-to-markdown.js` walker (run in the same
     webview), capped at 100 entries; entry images through the same download-and-cache path.
     FMHY's three rules: FEED-FIRST, OWN THE IMAGES, and extract the full content when the feed
     only carries a summary.
  F. Docs to update: Docs/WEB-ARTICLE-IMPORT.md, App/Resources/JS/VENDOR-NOTES.md (the BPC
     entries come out), README.md, PROGRESS_LOG.md.

WHAT IS ALREADY DONE FOR ITEM 4 (this session):
  * NEW file Packages/SpeechLogic/Sources/SpeechLogic/FeedParser.swift — WRITTEN, COMPILES,
    UNTESTED (no test file yet). It is a `public enum FeedParser` + `public struct Feed` in the
    package (pure logic, CI-testable, no new dependency):
      - `Feed` has `title`, `link`, `entries`, `format` (.rss / .atom / .rdf / .jsonFeed);
        `Feed.Entry` has `title`, `link`, `published`, `author`, `summary` (HTML), `content`
        (HTML), `imageURL`, plus `bodyHTML` and `needsFullText` (a summary-only entry is a teaser
        → the caller goes and fetches the entry's page).
      - `FeedParser.parse(data:)`, `.parse(xml:)`, `.isFeed(contentType:data:)`,
        `.looksLikeFeed(_:)`, `.parseDate(_:)` (RFC 822 + ISO 8601 + fractional seconds),
        `.sanitizeEntities(_:)` and `.firstImageURL(in:)`.
      - A tiny `XMLTree` (FoundationXML on Linux) builds an element tree; element names keep
        their NAMESPACE PREFIX on purpose — `content:encoded` (RSS's full body) must not collide
        with `content` (Atom's full body). `sanitizeEntities` rewrites the HTML named entities
        feeds use (`&nbsp;`, `&mdash;`, …) into numeric references, because XML knows five
        entities and `XMLParser` rejects the WHOLE document on the first undefined one.
      - RSS 2.0 (`item`/`description`/`content:encoded`/`pubDate`/`enclosure`/`media:content`),
        Atom (`entry`/`summary`/`content`/`published`/`updated`/`author>name`/rel=alternate links),
        RDF/RSS 1.0 (`rdf:RDF` root, `item` siblings of `channel`), JSON Feed 1/1.1
        (`items`/`content_html`/`date_published`/`author.name`/`image`/`attachments`).
      - `maxEntries = 100`.
    VERIFIED: `bash /tmp/slsubset.sh` → 181 tests green, and the new file COMPILES (the gate's
    KEEP list already contains FeedParser.swift). NOT verified: behaviour (no tests yet).
  * STILL TO WRITE: Packages/SpeechLogic/Tests/SpeechLogicTests/FeedParserTests.swift. The gate
    script already tries to copy it (`/tmp/slsubset.sh`, cp list) — with the file missing, the
    other test files still copy, so the gate stays green but the parser stays untested. Write
    the tests: RSS 2.0, Atom, RDF, JSON Feed, entity sanitising, date parsing, the
    content:encoded-vs-content distinction, needsFullText.
  * STILL TO WRITE: the WebArticleService wiring (feed detection, feed → one note, the walker
    run over the entry bodies, the full-content extraction for summary-only entries).

A note on the walker API (App/Resources/JS/html-to-markdown.js): the root entry is
`__snArticleToMarkdown(root, pageBaseURI, title)` where `root` is a DOM NODE. For feed entries,
parse the entry's HTML with DOMParser and hand the parsed node to the walker — exactly what the
existing code does with Readability's `content` string. Batch the entries: one JS call with a
JSON array of entry HTML strings, one JSON array of markdown strings back.

=====================================================================
ITEM 5 — "SPEAK FROM HERE" IN BOOKS: NOT STARTED
=====================================================================
The full plan is in the OLD handoff (lines 100-134). Read it there — it names the exact lines in
App/Sources/Views/BookWebView.swift (the UIEditMenuInteraction anchor at 152-192, the injected
`selectionScript` at 1176-1333, the "snsel" channel at 547-591, presentSelection at 593-631,
editMenuInteraction at 642-668), App/Sources/Views/BookReaderView.swift (onReadFromHere at
504-508 → readFromHere at 902-932) and App/Sources/Views/BookPDFReaderView.swift (no menu at
all — add "Speak from here" to the PDFKit selection menu). Audiobooks are excluded.
Practical shape: (a) make the frame-offset lookup SHADOW-ROOT aware (foliate renders into a
shadow root, so `document.querySelectorAll('iframe')` finds nothing), (b) a selection that lands
in the top-level document posts its rect with no offset, (c) confirm the menu is presented on
every path, (d) add the menu to the PDF reader. Keep the title "Read from here" (the notes use
that).

=====================================================================
HOUSE RULES (read before editing)
=====================================================================
- Commit style: `fix(scope): short imperative subject` / `feat(scope): …`, then a SEPARATE
  `PROGRESS_LOG: …` commit (entries go at the TOP of PROGRESS_LOG.md, newest first, narrative and
  specific — read the last two entries for the house voice). Every non-obvious decision gets a
  WHY comment. New pure logic goes into Packages/SpeechLogic WITH unit tests.
- Do NOT tag, do NOT release. The user asking for the IPA authorizes commit + push.
- CI is the only app-target build gate (no Swift/Xcode on this box).
- GIT IS FINE IN THIS SESSION (the main session's bash runs git quickly; it was the SUBAGENT
  sandboxes that hung on git — and the user has asked for NO subagents, do the work directly).
- After committing, PUSH: `git push origin batch-c-d-session`. All five commits go together.
- Suggested commit split for this round:
    1. `fix(notes): the note was hard to edit — one tap to type, the selection survives` (the
       three view files) + `PROGRESS_LOG: …` [ci skip]
    2. `feat(import): the feed parser and the import without the paywall pass` (FeedParser +
       tests + WebArticleService + RemoteImageStore + the deleted BPC files + the legacy stripper
       removal) + `PROGRESS_LOG: …` [ci skip]
    3. `fix(reading): speak from here in every book format` (BookWebView / BookReaderView /
       BookPDFReaderView) + `PROGRESS_LOG: …` [ci skip]

=====================================================================
VERIFICATION ON THIS BOX (no Swift toolchain; docker has one)
=====================================================================
- `bash /tmp/slsubset.sh` — the local package gate. It copies Packages/SpeechLogic into a
  throwaway swift:6.0 container, KEEPS only the pure-logic files (MathNotation, MathCommands,
  MarkdownSlashMenu, MarkdownText, SelectionOffsetMapper, SpeechSanitizer, PaywallHeuristics,
  TextHash, EpubTocParser, FeedParser) and their test files (MarkdownTextTests,
  SelectionOffsetMapperTests, PaywallHeuristicsTests, MarkdownSlashMenuTests,
  EpubTocParserTests, FeedParserTests), then `swift test`. Currently 181 tests green. The
  KEEP list and the cp list ALREADY name FeedParser — add the test file, do not edit the script.
- SYNTAX CHECK for the app target (CI is still the real gate, but this catches typos):
    docker run --rm -v "$PWD/App/Sources/Views":/src:ro -w /tmp swift:6.0 \
      swiftc -parse /src/MarkdownEditorView.swift /src/NoteEditorView.swift /src/MarkdownProseTextView.swift
  (-parse does not resolve imports, so UIKit/SwiftUI files parse fine; exit code 0 = clean.)
- Node harnesses: `node Scripts/test-reader-mode-extraction.js` (14/14) and
  `node Scripts/test-html-to-markdown.js`. Extend the latter with a feed-entry body case.

=====================================================================
THE FINISH LINE
=====================================================================
  1. Package tests green (bash /tmp/slsubset.sh) + node harnesses green.
  2. Commit (see the suggested split) + push origin batch-c-d-session.
  3. Record UTC timestamp + head SHA → `gh workflow run build.yml --ref batch-c-d-session` →
     find THAT run via `gh run list --commit <sha> --created ">=<timestamp>"` → watch it. If it
     fails: `gh run view <id> --log-failed | grep -E "error:"`, fix, commit, push, re-dispatch
     (one push = one run; the workflow cancels in-progress runs on the same ref).
  4. Green → `gh run download <id> -n SpeechnotesIOS -D dist/` (confirm the artifact name via
     the artifacts API) → verify the IPA's Info.plist (1.8.3 / 49) → hand the user the IPA path
     + run id + the device-test list.
  5. Final PROGRESS_LOG commit recording the green run id and the artifact path.
  6. Report: IPA path, run id, what changed, and the DEVICE-TEST LIST — the things only a device
     can confirm:
     * ITEM 6: open a note in the reading view → the "Edit" button is obvious; tap it → the
       keyboard comes up and the caret is at the end → type immediately (NO second tap into the
       text); in the editor, long-press a word → the menu shows Cut/Copy/Paste AND "Play from
       selection" (always there, greyed when playback is running); select a word and tap Bold →
       the selection survives and the caret lands after the inserted text; switch to the reading
       view → long-press a paragraph → Copy AND "Read from here"; change the reading size or the
       theme → the selection does not vanish.
     * ITEM 4: import a web article → it arrives in ONE pass (no 40 s wait), with its IMAGES
       visible immediately; import an RSS/Atom URL → ONE note with every entry, each entry's
       title, date and body, and the feed's images; a feed that only carries summaries gets the
       full article text for its entries; a paywalled page says so instead of pretending.
     * ITEM 5: long-press a passage in an epub, in a mobi/docx/txt (foliate), and in a PDF → the
       native menu with "Read from here" + Copy, and the read starts at the selected word;
       long-press a LINK → the LINK menu must survive.
     * The rounds already done: numbered lists + paragraph gaps in the preview; Nelson's
       contents showing Volume/Part/Chapter as a collapsible tree with sections landing on their
       anchors.
