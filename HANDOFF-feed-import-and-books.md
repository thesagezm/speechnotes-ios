HANDOFF — SpeechNotes iOS: the feed import + "speak from here" in books (round continues)
Repo: /home/sagestation/code/speechnotes-ios · branch batch-c-d-session · remote
github.com/thesagezm/speechnotes-ios (gh authenticated as thesagezm) · 2026-12-04.

READ FIRST: the two earlier handoffs are in the repo —
  HANDOFF-web-import-and-book-speech.md (the FULL diagnosis for the import
  rewrite and for the book speech menu — the evidence, the file targets, the
  research that is already done) and
  HANDOFF-import-books-editing.md (the delta that started this round).
Do NOT re-derive the old diagnosis. This file is the delta of THIS session:
what changed, what is left, and what to watch out for.

=====================================================================
STATE OF THE TREE (as of this handoff)
=====================================================================
  COMMITTED (this session's work — do not rewrite it):
    e1c1698 fix(notes): the note was hard to edit — one tap to type, the
            selection survives          (MarkdownEditorView, MarkdownProseTextView,
                                          NoteEditorView)
    0c22a6e PROGRESS_LOG: the note was hard to edit … [ci skip]
    cce4b35 feat(import): the feed parser and the import without the paywall
            pass                        (FeedParser.swift + FeedParserTests.swift,
                                          WebArticleService, RemoteImageStore,
                                          ImportService, NotesListView,
                                          html-to-markdown.js, the walker harness,
                                          and the DELETION of PaywallBypass.swift +
                                          bpc.en.user.js + bpc_func.js)
  STILL UNCOMMITTED: nothing. The tree is clean.
  ALREADY DONE SINCE THIS HANDOFF WAS WRITTEN (do NOT redo them):
    8cd53af PROGRESS_LOG: the feed parser, and the import without the paywall
            pass [ci skip]   ← the import round's log entry, which this file
              used to say was owed
    6a84de5 docs(import): the pipeline without the paywall pass, the feeds
            and the image capture   ← Docs/WEB-ARTICLE-IMPORT.md rewritten,
              VENDOR-NOTES.md's BPC rows removed, README updated, and two
              stale package comments corrected
  NOT PUSHED: origin/batch-c-d-session is still at 6f2eda6. Thirteen commits
  are waiting to go (72fd91a … 6a84de5).
  No CI run has been dispatched for this round.

The three things the user asked for: (4) the website import rewrite, (5)
"speak from here" in books, (6) note editing + selection.
  (6) DONE and committed.
  (4) DONE and committed — code, PROGRESS_LOG entry and docs.
  (5) NOT STARTED. That is the next agent's job.

=====================================================================
ITEM 6 — NOTE EDITING + SELECTION: DONE (e1c1698 + 0c22a6e)
=====================================================================
What it does (the full narrative is in PROGRESS_LOG.md, entry of 2026-12-03):
  * The reading view's corner pencil (40 % opacity) is now a real "Edit"
    BUTTON that switches to the editor AND hands it the keyboard — one tap
    from reading to typing.
  * The editor takes a focus TOKEN (`focusRequest: Int`), never a Bool: the
    old Bool relay force-resigned on every re-render ("one letter per tap").
    The coordinator waits for the view to be in a window, becomes first
    responder, parks the caret at the END of the note.
  * The nav-bar title field yields via @FocusState; the editor reports its
    focus back (`onFocusChanged`).
  * The selection round-trip is fixed: `applyText(_:selection:to:)` writes
    the text and THEN the intended range, and the text view's own reports
    during a programmatic write are ignored (`isApplyingEdit`). The user's
    own long-press always wins. Font changes and reading-view rebuilds keep
    the selection.
  * "Play from selection" is ALWAYS in the edit menu, greyed out when it
    cannot run (it used to vanish at offset 0 / short notes / during
    playback). Same for the preview's "Read from here".
  * A selection that starts at offset 0 is a real choice — the selection
    menu no longer punishes the reader for selecting the first line.
  * Verified: `swiftc -parse` on all three app files (syntax only). The
    app target can only be type-checked by CI.

=====================================================================
ITEM 4 — THE WEBSITE IMPORT: DONE (cce4b35) — WHAT CHANGED, EXACTLY
=====================================================================
A. THE PAYWALL BYPASS IS GONE (it never worked and cost a second full
   webview pass on EVERY import).
   * DELETED: App/Sources/Services/PaywallBypass.swift,
     App/Resources/JS/bpc.en.user.js, App/Resources/JS/bpc_func.js.
   * WebArticleService lost: `Route.bypass`, `Route.legacyStripped`,
     `Options.allowBypass`, the bypass branch, `bypassResultWins`,
     HeadlessArticlePass's `bypass`/`scripts` init params, the BPC user
     script injection, the "bpcFetch" script-message handler + its
     add/remove calls, `bypassSettleQuiet`/`bypassSettleCap`, and the whole
     GM bridge (`userContentController(_:didReceive:)`,
     `deliverBridgeCallback`, `bridgeCallbackJS`).
   * `PaywallHeuristics` + its package tests STAY — as a DIAGNOSTIC. The
     import now says so: `WebArticle.paywalled` is set from the inspection,
     and NotesListView appends
     "> This article looks paywalled — only what was public was captured."
     to the note.
B. TIMINGS: request 20 → 15 s (both `config.timeoutIntervalForRequest` and
   the explicit `request.timeoutInterval`), settleQuiet 2.5 → 1.5 s,
   settleCap 20 → 10 s, extractionTimeout 15 → 8 s. A new
   `conversionQuiet` (0.8 s) bounds the feed's batch conversion.
C. THE LEGACY REGEX STRIPPER LEAVES THE IMPORT PATH.
   `ImportService.legacyWebsiteText` is DELETED (and with it
   `maxWebPageBytes` / `maxWebPageTextChars`). `ImportService.websiteText`
   no longer falls back to it, and `NotesListView.importWebArticle` no
   longer calls it: on total failure the link is saved with the plain
   "Couldn't fetch the article — saved the link instead" message. The
   stripper's output was the "bad format" the device report named.
D. IMAGES ARE OWNED AT IMPORT TIME (`RemoteImageStore.cacheImages`).
   The image URLs are collected out of the extracted markdown and fetched
   WITH the article's referer + the mobile-Safari UA, ~6 concurrently,
   15 s each, capped at 60 images / 8 MB each, into the URL-keyed disk
   cache — so the preview renders from cache (no referer-less 403s) and
   they survive a reopen offline. `fetchCapped` gained an optional header
   set and an `allowHTTP` flag; `remoteImageURLs(in:allowHTTP:)` and
   `flexibleURL(_:allowHTTP:)` likewise. The ordinary "image typed into a
   note" path stays https-only.
E. FEEDS → ONE NOTE. New `Packages/SpeechLogic/Sources/SpeechLogic/
   FeedParser.swift` (+ `FeedParserTests.swift`, 24 tests) parses RSS 2.0,
   Atom, RSS 1.0/RDF and JSON Feed. `WebArticleService.article(from:)`
   sniffs the content type / the first bytes; a feed becomes ONE note:
   the feed title, then per entry `## Title`, the date, the entry link and
   the body. The bodies are converted by the EXISTING `html-to-markdown.js`
   walker, run over the whole feed in ONE webview call (`convertExtract` in
   WebArticleService — DOMParser + the walker; a page fetched for its full
   text goes through Readability first). Up to 100 entries; at most 6
   teaser-only entries get their own page fetched (3 at a time) for the
   FULL text — the third rule of the good readers.
F. The walker now resolves BARE relative links ("story") against the page's
   address instead of degrading them to plain text (feeds are full of
   them). The http(s)-only rule is unchanged — it is enforced by the URL
   constructor's protocol check.

THE PARSER HAD THREE REAL BUGS, FOUND BY ITS OWN TESTS (all fixed):
  * RSS 2.0 items were NEVER FOUND — they live inside `<channel>`, and the
    parser looked only at the root's children. `collectItems` now walks
    both shapes (RSS 2.0 nests them, RDF puts them beside the channel).
  * RDF was labelled `.rss` (the root is `rdf:rdf`, prefix included).
  * HTML bodies lost their TAGS: the XML parser saw `<p>` as an element.
    The tree now captures CDATA verbatim and REBUILDS raw child elements
    as markup (`Node.markup`, `Node.outerMarkup`), and the body fields
    (`description`, `content:encoded`, `summary`, `content`) read the
    markup while titles/dates read the plain text.
  * Also fixed: the entity sanitiser ate the text after a bare `&` (it
    looked for the next ";" anywhere in the document) — now only a real
    `&name;` / `&#123;` / `&#xAB;` is treated as a reference, a bare "&"
    is escaped to `&` (XML forbids a raw one), and `looksLikeFeed` no
    longer calls any `<?xml …?>` document a feed.

VERIFIED: `bash /tmp/slsubset.sh` → 205 tests, 0 failures (24 new feed
tests). `node Scripts/test-html-to-markdown.js` → 58/58 (5 new feed-entry
cases). `node Scripts/test-reader-mode-extraction.js` → 14/14.
`swiftc -parse` clean on WebArticleService / RemoteImageStore /
ImportService / NotesListView / AppearanceSettingsView.
NOT verified: type-checking (no Swift toolchain for the app target here —
CI is the gate) and anything that needs a device.

WATCH OUT (the next agent should not "simplify" these away):
  * `convertExtract`'s JavaScript has NEVER RUN ON A DEVICE. It lives
    inside a Swift string literal, so a typo is invisible to the parse
    check and to the node harnesses — only CI (Swift) and a real import
    can catch it. If a feed imports as an empty or ragged note, this JS is
    the first suspect.
  * `article(from:)` now downloads the images INLINE (20 s budget, 6 at a
    time). A slow CDN must not hold the import hostage — the budget is
    what stops it; do not remove it without a replacement.
  * The feed note's per-entry shape is `## Title`, the date, the entry
    link, the body. The note title is the FEED's title.

=====================================================================
ITEM 5 — "SPEAK FROM HERE" IN BOOKS: NOT STARTED (the next agent's job)
=====================================================================
The full plan is in HANDOFF-web-import-and-book-speech.md, lines 100-134
(the diagnosis, the evidence and the research). Read it — do not re-derive.
The exact current targets (they moved in this session's commits, so use
these, not the old line numbers):

  App/Sources/Views/BookWebView.swift
    * 125-131  the "snsel" script-message channel + the selectionScript
                injection (`.atDocumentEnd`, `forMainFrameOnly: false`)
    * 160-192  the `UIEditMenuInteraction` on a non-intercepting anchor
    * 294      the Coordinator (`WKURLSchemeHandler, WKScriptMessageHandler,
                UIEditMenuInteractionDelegate`)
    * 553-597  the "snsel" channel handler
    * 601-631  `presentSelection(_:)` / `presentSelectionMenu(at:)`
    * 650-700  `editMenuInteraction(_:menuFor:suggestedActions:)` — the
                "Read from here" + "Copy" menu
    * 1211+    `selectionScript` — and at ~1249 the frame-offset lookup:
                `document.querySelectorAll('iframe')`. FOLIATE RENDERS INTO
                A SHADOW ROOT, so that lookup finds NOTHING and the menu is
                never raised for foliate books (mobi/azw3/fb2/rtf/txt/md/html).
                This is the core of the fix.
  App/Sources/Views/BookReaderView.swift
    * 511      `onReadFromHere:` (the wiring)
    * 1000     `readFromHere(_:)` → BookPlaybackController.chapterText →
                SelectionOffsetMapper → player.playFrom
  App/Sources/Views/BookPDFReaderView.swift
    * 954+     `BookPDFView` (the PDFKit view) — there is NO selection menu
                at all. Add "Read from here" to the PDFKit selection menu
                (PDFView's own menu), mapping the selection onto the
                page's speech text the same way the web reader does.
  Audiobooks (BookAudioReaderView) stay EXCLUDED — no text.

Practical shape (from the old handoff, still right):
  (a) make the frame-offset lookup SHADOW-ROOT aware (walk the shadow
      tree, not just `document.querySelectorAll('iframe')`);
  (b) a selection that lands in the TOP-LEVEL document posts its rect with
      no offset;
  (c) confirm the menu is presented on EVERY path (epub iframe, foliate
      shadow root + its sandboxed blob: iframes, the native "pages"
      pipeline);
  (d) add the menu to the PDF reader.
  Keep the title "Read from here" — the notes use that.

=====================================================================
THE PROGRESS_LOG ENTRY FOR THE IMPORT ROUND — DONE (8cd53af)
=====================================================================
It is written, at the TOP of PROGRESS_LOG.md, in the house voice. It covers
the bypass's removal and WHY (it never worked, it cost a second webview
pass on every import), the timing cuts, the legacy stripper's removal, the
three parser bugs the tests found, the feed → one note rule and its three
rules, the image capture with the referer, and the paywall DIAGNOSTIC (the
note now says so). Do not write it again.
What is STILL owed in PROGRESS_LOG.md: the FINAL entry, recording the green
CI run and the artifact path (step 6 of the finish line).

=====================================================================
DOCS — DONE, except the last one
=====================================================================
  ALREADY DONE in 6a84de5:
    * Docs/WEB-ARTICLE-IMPORT.md — rewritten for the new pipeline: no
      bypass, the new timings (table), the feed path, the image capture, the
      legacy stripper's end.
    * App/Resources/JS/VENDOR-NOTES.md — the two BPC rows are OUT, and the
      walker's relative-link change has a line.
    * README.md — the import features (feeds as one note, images cached at
      import).
  STILL OWED:
    * PROGRESS_LOG.md — the FINAL entry recording the green CI run and the
      artifact path (the import round's own entry is already in).

=====================================================================
HOUSE RULES (read before editing)
=====================================================================
- Commit style: `fix(scope): short imperative subject` / `feat(scope): …`,
  then a SEPARATE `PROGRESS_LOG: … [ci skip]` commit. Every non-obvious
  decision gets a WHY comment. New pure logic goes into
  Packages/SpeechLogic WITH unit tests.
- Do NOT tag, do NOT release. The user asking for the IPA authorizes
  commit + push.
- CI is the only app-target build gate (no Swift/Xcode on this box).
- GIT IS FINE IN THIS SESSION (the main session's bash runs git quickly;
  it was the SUBAGENT sandboxes that hung on git — and the user has asked
  for NO subagents, do the work directly).
- After committing, PUSH: `git push origin batch-c-d-session`. All thirteen
  waiting commits go together.
- Suggested commit split for what is left:
    1. `fix(reading): speak from here in every book format` (BookWebView /
       BookReaderView / BookPDFReaderView) + `PROGRESS_LOG: … [ci skip]`
    2. the final `PROGRESS_LOG: … [ci skip]` recording the green CI run and
       the artifact path (step 6 of the finish line).
  The import round's docs and log entry are DONE — do not redo them.

=====================================================================
VERIFICATION ON THIS BOX (no Swift toolchain; docker has one)
=====================================================================
- `bash /tmp/slsubset.sh` — the local package gate. It copies
  Packages/SpeechLogic into a throwaway swift:6.0 container, KEEPS only
  the pure-logic files (MathNotation, MathCommands, MarkdownSlashMenu,
  MarkdownText, SelectionOffsetMapper, SpeechSanitizer, PaywallHeuristics,
  TextHash, EpubTocParser, FeedParser) and their test files (MarkdownText,
  SelectionOffsetMapper, MarkdownSlashMenu, PaywallHeuristics, EpubTocParser,
  FeedParser), then `swift test`. Currently 205 tests green. The KEEP list
  and the cp list ALREADY name FeedParser — do not edit the script.
- SYNTAX CHECK for the app target (CI is still the real gate, but this
  catches typos):
    docker run --rm -v "$PWD/App/Sources":/src:ro -w /tmp swift:6.0 \
      swiftc -parse /src/Views/BookWebView.swift /src/Views/BookReaderView.swift \
      /src/Views/BookPDFReaderView.swift
  (-parse does not resolve imports; exit code 0 = clean.)
- Node harnesses: `node Scripts/test-reader-mode-extraction.js` (14/14) and
  `node Scripts/test-html-to-markdown.js` (58/58).

=====================================================================
THE FINISH LINE
=====================================================================
  1. Item 5 done + the PROGRESS_LOG entry for the import round + the docs.
  2. Package tests green (bash /tmp/slsubset.sh) + node harnesses green.
  3. Commit + push origin batch-c-d-session.
  4. Record UTC timestamp + head SHA → `gh workflow run build.yml --ref
     batch-c-d-session` → find THAT run via `gh run list --commit <sha>
     --created ">=<timestamp>"` → watch it. If it fails: `gh run view <id>
     --log-failed | grep -E "error:"`, fix, commit, push, re-dispatch (one
     push = one run; the workflow cancels in-progress runs on the same ref).
  5. Green → `gh run download <id> -n SpeechnotesIOS -D dist/` (confirm the
     artifact name via the artifacts API) → verify the IPA's Info.plist
     (1.8.3 / 49) → hand the user the IPA path + run id + the device-test
     list.
  6. Final PROGRESS_LOG commit recording the green run id and the artifact
     path.
  7. Report: IPA path, run id, what changed, and the DEVICE-TEST LIST.

=====================================================================
THE DEVICE-TEST LIST (the things only a device can confirm)
=====================================================================
  * ITEM 6: open a note in the reading view → the "Edit" button is obvious;
    tap it → the keyboard comes up and the caret is at the end → type
    immediately (NO second tap into the text); in the editor, long-press a
    word → the menu shows Cut/Copy/Paste AND "Play from selection" (always
    there, greyed when playback is running); select a word and tap Bold →
    the selection survives and the caret lands after the inserted text;
    switch to the reading view → long-press a paragraph → Copy AND "Read
    from here"; change the reading size or the theme → the selection does
    not vanish.
  * ITEM 4: import a web article → it arrives in ONE pass (no 40 s wait),
    with its IMAGES visible immediately; import an RSS/Atom URL → ONE note
    with every entry, each entry's title, date and body, and the feed's
    images; a feed that only carries summaries gets the full article text
    for its entries; a paywalled page says so instead of pretending.
  * ITEM 5: long-press a passage in an epub, in a mobi/docx/txt (foliate),
    and in a PDF → the native menu with "Read from here" + Copy, and the
    read starts at the selected word; long-press a LINK → the LINK menu
    must survive.
  * The rounds already done: numbered lists + paragraph gaps in the preview;
    Nelson's contents showing Volume/Part/Chapter as a collapsible tree
    with sections landing on their anchors.
