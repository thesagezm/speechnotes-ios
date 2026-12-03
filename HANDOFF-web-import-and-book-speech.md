HANDOFF — SpeechNotes iOS: website import rewrite + "speak from here" in books
Repo: /home/sagestation/code/speechnotes-ios · branch batch-c-d-session · remote
github.com/thesagezm/speechnotes-ios (gh authenticated as thesagezm) · today 2026-12-03.

Rounds 1–3 of the four v1.8.3 device reports are DONE and COMMITTED:
72fd91a (fix preview: one paragraph per block) + 329c805 (log),
f299f49 (fix epub: the Nelson TOC fixes) + 9a8aece (log).
Working tree CLEAN at 9a8aece; origin/batch-c-d-session still at 6f2eda6
(NOT pushed yet — this handoff's new work pushes all four commits).

THE ASK (5 reports). 1) markdown preview broke (DONE 72fd91a). 2) keep v1.8.3's
text selection (DONE by construction — untouched). 3) port the Linux app's
Nelson TOC fixes (DONE f299f49). 4) website import is bad: no images, slow,
no nice site/RSS format; research RSS readers + open-source options; remove the
paywall bypass (NEVER worked) — NOT STARTED, this is the main job. 5) NEW ask
from the user in this session: "also add the option to speak from here in books
aswell... all the formats except maybe audiobooks among that long press taskmenu"
— NOT STARTED.

User decisions ALREADY MADE (do not re-open): website/RSS import stays a NOTE
(not a book, no TOC, no book import) and keeps clean reader-style text (our
typography, no site CSS). Do NOT tag and do NOT release — the release decision
is the user's; the user asking for the IPA authorizes commit + push.

=====================================================================
ITEM 4 — THE WEBSITE IMPORT (NOT STARTED)
=====================================================================
State: App/Sources/Services/WebArticleService.swift (771 lines) is UNTOUCHED.
Pipeline today: URLSession fetch (URLRequest timeout 20s, 3MB page cap,
mobile-Safari UA) → parse(html:) runs Readability 0.5.0
(App/Resources/JS/readability.js) + our DOM→Markdown walker
(App/Resources/JS/html-to-markdown.js) inside one offscreen HeadlessArticlePass
WKWebView (loadHTMLString) → THEN A SECOND FULL WEBVIEW PASS that injects the
Bypass-Paywalls-Clean stack on EVERY import (Options.allowBypass=true,
PaywallBypass.loadScripts(); settle quiet 4.0s / cap 40s / extraction 15s; the
GM bridge "bpcFetch" at ~713-751; bypassResultWins picks the winner) → and if
the fetch found nothing, a third plain-render pass. ImportService
(.legacyWebsiteText, a regex tag-stripper) is the legacy fallback.
Result becomes a NOTE: NotesListView.importWebArticle (715-785; body built
755-782: title + markdown + [Source](url), renderMarkdown auto-enabled only if
never set).

WHY IT IS BROKEN (evidence, do not re-derive):
- The BPC pass is the latency and has never produced a usable result → REMOVE IT.
  Delete App/Sources/Services/PaywallBypass.swift, App/Resources/JS/bpc.en.user.js,
  App/Resources/JS/bpc_func.js. From WebArticleService: Route.bypass, Options.allowBypass,
  the whole bypass branch in article(from:), bypassResultWins + its PaywallHeuristics.bypassWins
  call, HeadlessArticlePass's `bypass` init param, the BPC user-script injection block,
  the "bpcFetch" script-message handler + add/removeScriptMessageHandler calls,
  bypassSettleQuiet/bypassSettleCap. KEEP PaywallHeuristics + its tests as a
  DIAGNOSTIC only: when the page looks walled, the import says so ("this article
  looks paywalled; only what was public was captured") instead of silently pretending.
- Cut the timings: request 20→15s, settleQuiet 2.5→1.5s, settleCap 20→10s,
  extractionTimeout 15→8s. The rendered-webview pass STAYS, but only as the
  fallback for JS app shells, and without the bypass. Expected: a normal article
  goes from two full webview passes to one.
- The legacy regex stripper (ImportService.legacyWebsiteText) LEAVES the import
  path — it is the "bad format" the user saw. On total failure, report a clear
  error instead of a flattened blob.
- IMAGES: the walker emits ![alt](https://publisher/img.jpg) but RemoteImageStore
  (App/Sources/Services/RemoteImageStore.swift, 303 lines) fetches images HTTPS-ONLY
  with NO referer/UA (fetchCapped 246-287), and the preview prefetches them SEQUENTIALLY
  (NoteEditorView.prefetchImagesIfAutomatic) → most publisher CDNs refuse →
  broken-image glyphs.
  FIX: at import, collect the image URLs out of the extracted markdown and download
  them WITH the article's Referer + the mobile-Safari UA, ~6 concurrently, 15s each,
  capped at 60 images / 8MB each, into the existing URL-keyed disk cache
  (RemoteImageStore.store). fetchCapped gains an optional header set and an allowHTTP
  flag (project.yml already has NSAllowsArbitraryLoads=true, so plain http is allowed
  by ATS — the current https-only rule in RemoteImageStore is a self-imposed limit;
  the ordinary "image typed into a note" path keeps https-only). The preview then
  renders from cache: no referer-less 403s, no sequential fetch at note-open time,
  and they survive a reopen offline.
- NO RSS/ATOM SUPPORT AT ALL: a feed URL is treated as a web page, Readability finds
  nothing, it falls through to the stripper. New file
  Packages/SpeechLogic/Sources/SpeechLogic/FeedParser.swift: Foundation XMLParser
  (the same pattern as EpubInfo/Fb2Parser → NO new SwiftPM dependency, unit-testable
  in CI), covering RSS 2.0 (title/link/description/content:encoded/pubDate/author/enclosure),
  Atom (entry/summary/content/updated/author), RDF/RSS 1.0, and JSON Feed.
  IMPORTANT for Linux testing: start the file with `#if canImport(FoundationXML) import
  FoundationXML #endif` (FoundationXML is a separate module on Linux — that is why the
  package cannot compile wholesale here; see Verification).
  Detection in WebArticleService.article(from:): by content type
  (application/rss+xml, application/atom+xml, application/feed+json) or by sniffing the
  first bytes (<rss, <feed, <rdf:RDF, {). Every entry point (toolbar, clipboard, share
  extension, speechnotes://import?url=) calls that one function, so feeds work everywhere.
- A feed becomes ONE NOTE: feed title, then per entry `## Title`, the date, and the body —
  the entry's HTML converted by the EXISTING html-to-markdown.js walker (run in the same
  webview), capped at 100 entries; entry images through the same download-and-cache path.
- RESEARCH IS DONE, DO NOT REDO: FMHY's RSS readers (Feeder, ReadYou, CapyReader, Twine —
  all open source) teach three rules: FEED-FIRST (never scrape the page), images fetched
  WITH the site's referer and cached locally, and full-content extraction when the feed
  carries only a summary. The app already vendors the right extraction tools (Readability +
  our walker) — the failures were around them. Considered and rejected: FeedKit / SwiftSoup
  (new SwiftPM deps, network at build time) and RSSHub (a server to run — wrong shape for
  an offline app).
- Docs to update: Docs/WEB-ARTICLE-IMPORT.md, App/Resources/JS/VENDOR-NOTES.md, README.md,
  PROGRESS_LOG.md.

=====================================================================
ITEM 5 — "SPEAK FROM HERE" IN BOOKS (NOT STARTED)
=====================================================================
The book webview ALREADY HAS a native selection menu, and it is wired but
half-configured per format. Read these first:
- App/Sources/Views/BookWebView.swift: `UIEditMenuInteraction` on a non-intercepting
  anchor (lines 152-192), the injected `selectionScript` (1176-1333), the "snsel"
  channel (547-591), presentSelection/presentSelectionMenu (593-631), and
  editMenuInteraction(_:menuFor:suggestedActions:) with "Read from here" + "Copy"
  (642-668). BookSelection (selectedText/blockText/blockOffset) + SelectionOffsetMapper
  is the same contract the notes use.
- App/Sources/Views/BookReaderView.swift: onReadFromHere is wired at 504-508 to
  readFromHere(_:) at 902-932 (BookPlaybackController.chapterText → SelectionOffsetMapper
  → player.playFrom).
The user says the long-press menu should offer it for ALL formats except audiobooks.
So: verify and fix the menu per rendering path —
  * EPUB (epub.js shell, renders in an IFRAME) — selectionScript is forMainFrameOnly:false,
    check the menu actually appears there;
  * foliate-rendered documents (.mobi/.azw3/.fb2/.rtf/.txt/.md/.html, App/Resources/foliatejs
    sn-shell-ios.js — view.js renders into a SHADOW ROOT, and the paginator renders sections
    into sandboxed blob: iframes): a selection there may not reach a top-frame-only or
    light-DOM listener; the frame-offset relay (selectionScript 1214-1270) only walks
    document.querySelectorAll('iframe') and finds NOTHING in a shadow root, so the menu is
    never raised for foliate books;
  * the "pages" pipeline (native documents, nativeReaderScript injected at document start) —
    same question;
  * PDF (BookPDFReaderView.swift — PDFKit's own selection menu) — add "Speak from here"
    there so PDF matches;
  * audiobook (BookAudioReaderView) — EXCLUDED, no text.
Practical shape of the fix: (a) make the frame-offset lookup shadow-root aware (walk the
shadow tree), (b) if the selection lands in a top-level document directly, post the rect
without any offset, (c) confirm the menu is presented for every path, (d) add the same menu
to the PDF reader. Titles can stay "Read from here" (the notes use that; the user said
"speak from here" describing the ACTION, not the label) — keep them consistent.
No new user prompt needed for the label; keep consistency.

=====================================================================
HOUSE RULES (read before editing)
=====================================================================
- Commit style: `fix(scope): short imperative subject` / `feat(scope): …`, then a SEPARATE
  `PROGRESS_LOG: …` commit (PROGRESS_LOG entries go at the TOP of PROGRESS_LOG.md, newest
  first, narrative and specific — read the last two entries for the house voice). Every
  non-obvious decision gets a WHY comment. New pure logic goes into Packages/SpeechLogic
  WITH unit tests.
- Do NOT tag, do NOT release. This is a device-test build; the release decision is the user's.
- CI is the only app-target build gate (no Swift/Xcode on this box).
- GIT IS FINE IN THIS SESSION (the main session's bash runs git quickly; it was the SUBAGENT
  sandboxes that hang on git — but the user has asked for NO subagents, do the work directly).
- After committing, PUSH: `git push origin batch-c-d-session`. All four commits go together.
- The FINISH LINE (same as the previous round):
  1. Package tests green (Linux subset gate — see Verification), Node harnesses green
     (node Scripts/test-reader-mode-extraction.js — 14/14 — and node Scripts/test-html-to-markdown.js;
     extend the latter with a feed-entry body case).
  2. commit fix(import): … + PROGRESS_LOG: … ; commit fix(reading): … (books) + PROGRESS_LOG: … ;
     git push origin batch-c-d-session.
  3. Record UTC timestamp + head SHA → `gh workflow run build.yml --ref batch-c-d-session` →
     find THAT run via `gh run list --commit <sha> --created ">=<timestamp>"` → watch it. If it
     fails: `gh run view <id> --log-failed | grep -E "error:"`, fix, commit, push, re-dispatch
     (one push = one run; the workflow cancels in-progress runs on the same ref).
  4. Green → `gh run download <id> -n SpeechnotesIOS -D dist/` (confirm the artifact name via
     the artifacts API) → verify the IPA's Info.plist (1.8.3 / 49) → hand the user the IPA path
     + run id + the device-test list.
  5. Final PROGRESS_LOG: commit recording the green run id and the artifact path.
  6. Report: IPA path, run id, what changed, and the DEVICE-TEST LIST — the things only a device
     can confirm: numbered lists + paragraph gaps in the preview; the selection menu still
     offering Copy AND "Read from here"; an imported article showing its images immediately;
     an RSS URL importing as one note with every entry; "speak from here" in the long-press
     menu for epub, mobi/docx/txt (foliate), pdf; and Nelson's contents showing Volume/Part/
     Chapter as a collapsible tree with sections landing on their anchors.

=====================================================================
VERIFICATION ON THIS BOX (no Swift toolchain; docker has one)
=====================================================================
- `bash /tmp/slsubset.sh` is the local package gate (I wrote it): it copies
  Packages/SpeechLogic into a throwaway swift:6.0 container, KEEPS only the pure-logic files
  (MathNotation, MathCommands, MarkdownSlashMenu, MarkdownText, SelectionOffsetMapper,
  SpeechSanitizer, PaywallHeuristics, TextHash, EpubTocParser, FeedParser) and their test files
  (MarkdownTextTests, SelectionOffsetMapperTests, PaywallHeuristicsTests,
  MarkdownSlashMenuTests, EpubTocParserTests, FeedParserTests), then `swift test`.
  It currently runs 181 tests green. WHY the subset: the package targets Apple platforms
  (CryptoKit/PDFKit/ImageIO/Compression/UniformTypeIdentifiers have no Linux twin, and
  FoundationXML is a separate module), so the full package only compiles on macOS. CI's
  logic-tests job (macos-latest) runs the FULL package — keep that green.
  If you add a new source file the tests need, add it to the KEEP list AND its test file to the
  cp list in /tmp/slsubset.sh.
- /tmp/parsecheck.sh no longer exists; the app target cannot be syntax-checked locally either.
  CI is the gate for App/.
- Node harnesses: `node Scripts/test-reader-mode-extraction.js`, `node Scripts/test-html-to-markdown.js`.

=====================================================================
WHAT THE DONE ROUNDS ACTUALLY CHANGED (so you don't redo them)
=====================================================================
- 72fd91a: MarkdownProseTextView.buildDocument now appends "\n" after EVERY paragraph carrying
  that paragraph's style; appendSpans attaches the style to EVERY run; listParagraphs MEASURES
  the marker column (max(20, ceil(widest)+8)); MarkdownText.orderedListMarkers/bulletListMarkers
  (GFF numbering restarts per nesting level) are shared by the SwiftUI list and the text view.
  The UITextView selection/menu/offset-mapping is untouched.
- f299f49: new Packages/SpeechLogic/Sources/SpeechLogic/EpubTocParser.swift (Linux's stack parser
  ported — one frame per navPoint, a slot reserved at open so rows come out in document order and
  every CONTAINER keeps its row; fragment per row; richer(nav, ncx) picks the nesting document;
  spineIndex exact-path-then-basename; percent decode). EpubTocEntry gained fragment + spineIndex.
  EpubInfo got richer-TOC choice + manifest-order spine fallback. Book.swift: BookTocEntry.fragment,
  Book.tocVersion (2), and a HAND-WRITTEN Decodable init (the synthesized one ignores defaults, so
  any book whose manifest predates forceOCR/docEngineTried/tocVersion would have been INVISIBLE —
  Vanish-from-shelf bug fixed on the way). BooksStore: writes fragment/spineIndex/tocVersion=2 and
  re-parses once for books with tocVersion<2. BookReaderView: depth-jump tree semantics
  (tocHasChildren = next row deeper), indent capped at 6 levels, sheet opens FOLDED with the active
  path open, synthesized "Chapter N" rows when no TOC, the voice follows a TOC jump.
  reader.js/sn-shell-ios.js readerGoChapter(index, fragment); BookWebView.tocEntries splits the
  fragment off the href. Tests: Packages/SpeechLogic/Tests/SpeechLogicTests/EpubTocParserTests.swift
  (18 tests, Nelson-shaped fixture).

STATE: items 4 and 5 are diagnosed in full above with exact file targets, but NO code written.
Nothing pushed, no CI run for this round yet.