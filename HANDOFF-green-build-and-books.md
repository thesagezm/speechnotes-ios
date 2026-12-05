HANDOFF — SpeechNotes iOS: a GREEN build behind us, "Read from here" in books ahead
Repo: /home/sagestation/code/speechnotes-ios · branch batch-c-d-session · remote
github.com/thesagezm/speechnotes-ios (gh is authenticated as thesagezm) · 2026-12-05.

You are picking up a branch that, for the first time in twelve days, BUILDS.
One job is left of what the user asked for: "Read from here" in every book
format except audiobooks. Everything below is either done, or a fact you
need so as not to repeat this round's mistakes. Read it all before typing.

=====================================================================
READ THIS FIRST — WHICH HANDOFF IS THE AUTHORITY
=====================================================================
This file SUPERSEDES the three earlier handoffs in the repo:
  HANDOFF-web-import-and-book-speech.md
  HANDOFF-import-books-editing.md
  HANDOFF-feed-import-and-books.md
Where they disagree with this file, THIS FILE IS RIGHT. What they still
say, and the truth now:
  * "the PROGRESS_LOG entry for the import round is owed"  DONE (8cd53af)
  * "the docs need updating"                               DONE (6a84de5)
  * "the feed's `convertExtract` JavaScript has never run on a
     device — the first suspect if a feed imports empty"  it has now run in a real
                                                           browser engine, and it works.
                                                           It has STILL never run on a device.
  * "the local gate is bash /tmp/slsubset.sh"              that file is GONE. The gate
                                                           is Scripts/logic-subset-gate.sh
  * "one push = one run"                                   FALSE on this branch
  * item 5's diagnosis: "the iframe lookup is not shadow-
     root aware, so the menu never rises"                  INCOMPLETE, and it mispredicts the
                                                           symptom. ITEM 5 below corrects it.
You do not need to open the old handoffs. ITEM 5 below carries everything
from them that is still true.

=====================================================================
STATE OF THE TREE
=====================================================================
  HEAD is the commit of this file. It is pushed, and the tree is clean.

  THE BUILD OF RECORD — CI run 47556427795, on f70242f, GREEN: all 8 jobs
    (logic tests, 734 tests on macOS; the unsigned IPA; six spikes).
    Dispatched 2026-12-05 18:54 UTC, by workflow_dispatch.

  THE IPA OF RECORD — dist/run-47556427795/SpeechnotesIOS.ipa
    23,117,578 bytes
    sha256 13901d24bff4f9edac10165048d38b066010d221dd2d61011df07652424413b2
    Info.plist: com.speechnotes.ios · 1.8.3 (49) · minimum iOS 18.0
    It contains items 4 and 6. It does NOT contain item 5.
    (dist/ is git-ignored. The previous device build, 2026-11-23, sits
    beside it as dist/SpeechnotesIOS.ipa — leave it there.)

  NOTHING IS IN FLIGHT. Confirm that before you dispatch anything:
       gh run list --workflow build.yml --branch batch-c-d-session --limit 3 \
         --json databaseId,status,conclusion,headSha,createdAt

  Every commit after f70242f touches only PROGRESS_LOG.md, the handoff
  files and Scripts/logic-subset-gate.sh — none of them a build input (the
  workflow runs Scripts/version-check.sh, the node harness and
  Scripts/package-ipa.sh). So that run IS the build of this branch:
       git diff --stat f70242f HEAD
  No CI run was dispatched for those commits, on purpose. The next build
  is YOURS, on item 5's head.

  THE CI STORY OF THE ROUND BEFORE THIS — one error at a time:
    47302790055  on 4ddfe9a  RED    logic tests: 2 stale EpubTests
                                     IPA: 5 compile errors
    47307251628  on 24d26a3  RED    logic tests GREEN (734)
                                     IPA: 1 error (WebArticleService:350)
    47319075761  on 73b96b9  RED    logic tests GREEN
                                     IPA: 1 error (WebArticleService:356)
    47556427795  on f70242f  GREEN  all 8 jobs
  The last green build before those was 45179341329 on 2cd80dd
  (2026-11-23). Four code rounds were committed on top of it without one.

  COMMITS THIS CHAIN, oldest first (origin was at 6f2eda6 before it):
    72fd91a fix(preview) …             329c805 PROGRESS_LOG … [ci skip]
    f299f49 fix(epub) …                9a8aece PROGRESS_LOG … [ci skip]
    1902eea docs: handoff              e1c1698 fix(notes) …
    0c22a6e PROGRESS_LOG … [ci skip]   cce4b35 feat(import) …
    ca3d389 docs: handoff              8cd53af PROGRESS_LOG … [ci skip]
    6a84de5 docs(import) …             4ddfe9a docs: handoff
    4584005 fix(build) …               24d26a3 PROGRESS_LOG … [ci skip]
    73b96b9 fix(build) …               7c675e7 fix(build) …
    f70242f test(import) …             083e351 PROGRESS_LOG: corrected … [ci skip]
    33aee64 test(logic): the package gate, in the repo
    7cf085d PROGRESS_LOG: the first green build in twelve days … [ci skip]

=====================================================================
THE FIRST TEN MINUTES
=====================================================================
  1. Nothing to watch and nothing to wait for.
  2. Take the baseline BEFORE you change anything. All three are fast:
       ./Scripts/logic-subset-gate.sh
         → GATE: 205 tests, 0 failures, in 1 test bundle (0m35s)
           GATE: GREEN — all 6 kept test classes ran          (exit 0)
       node Scripts/test-html-to-markdown.js                  → 58 passed
       node Scripts/test-reader-mode-extraction.js            → 14 passed
     If any of them is not green before you start, STOP and say so. Do not
     "fix" your way to a baseline.
  3. Read ITEM 5 to the end. Then start it.

=====================================================================
WHAT IS DONE — DO NOT REDO IT
=====================================================================
ITEM 6 — NOTE EDITING + SELECTION.  e1c1698, logged in 0c22a6e.
ITEM 4 — THE WEBSITE IMPORT.  cce4b35, logged in 8cd53af, documented in
  6a84de5 (Docs/WEB-ARTICLE-IMPORT.md rewritten; VENDOR-NOTES.md's BPC rows
  out; README updated).
  The detail of both is in PROGRESS_LOG.md, newest first.
THE BUILD ROUND.  4584005 + 73b96b9 + 7c675e7, logged in 24d26a3 and
  corrected in 083e351: two stale tests (EpubTests expected `spineIndex:
  nil`; the TOC round resolves it now) and six compile errors — four from
  the import round, two from the notes round, each listed by origin in the
  log. The first version of that entry blamed the earlier rounds for errors
  that were mostly this round's own. The corrected text is the truth; do
  not restore the old one from the git history.
THE FEED'S JAVASCRIPT RUNS. The old "first suspect" is retired. The
  `convertExtract` script was lifted out of the Swift literal by
  Scripts/extract-feed-conversion-js.js (new, f70242f) and evaluated in a
  desktop browser with a real DOMParser and the repo's own readability.js
  and html-to-markdown.js: the <base href> injection resolves relative URLs
  against the ENTRY's url, the Readability branch works, the walker runs on
  both. NOT proven by that: WebKit on a device, and the Swift around the
  call (the JSON payload, the settle loop, the 0.8 s `conversionQuiet`).
  Syntax check any time:
       node Scripts/extract-feed-conversion-js.js /tmp/convert.js \
         && node --check /tmp/convert.js
THE PACKAGE GATE, IN THE REPO.  33aee64, logged in 7cf085d:
  ./Scripts/logic-subset-gate.sh → 205 tests = 138 in the six kept
  SpeechLogic classes (MarkdownText 48, FeedParser 24, MarkdownSlashMenu
  21, EpubTocParser 18, SelectionOffsetMapper 14, PaywallHeuristics 13)
  + 67 in the slide-deck suite. About 35 seconds.
  How it works: it copies Packages/SpeechLogic into a scratch directory,
  keeps ONLY the files in its KEEP lists, seeds SPM's cache from the
  package's own .build, and runs `swift test` in a swift:6.0 container —
  as the host user, with the REAL Package.swift, unchanged.
  What it refuses to do (each guard earned its place this round):
    • run with a KEEP name that matches no file           → exit 2
    • run if the prune did not leave exactly the KEEP
      lists                                              → exit 2
    • call green if the log contains "ignoring target"   → exit 1
    • call green unless every kept test class appears
      in the log by name                                 → exit 1
  The story behind those guards is in the log entry. The short version:
  the first version of the script deleted all six kept test files by
  comparing names against stems, which left an EMPTY test target — which
  SwiftPM on Linux drops from the run with one warning line, before
  exiting 0 on the tests that were left. It printed "67 tests, 0 failures".
  If you ever see "ignoring target" from swift test, it means exactly
  that: a test module with no Swift sources. Not C dependencies.

=====================================================================
ITEM 5 — "READ FROM HERE" IN BOOKS. NOT STARTED. THIS IS THE JOB.
=====================================================================
The user's ask: the long-press menu that starts the voice at a selected
passage should work in EVERY book format except audiobooks (no text). The
label is "Read from here" — the notes use that title, and the user says
"speak from here" for the ACTION. Keep the label.

Everything here was read off THIS tree on 2026-12-05. It is a reading of
the code. Nobody has watched it run on a device — there is none on this
box — so "what the reader sees today" is listed as UNKNOWN, further down.

THE WIRES THAT ALREADY WORK — do not rewrite them
  App/Sources/Views/BookReaderView.swift (1265 lines)
    424   webSurface → BookWebView(…)
    511   onReadFromHere: { selection in … await readFromHere(selection) }
    1000  private func readFromHere(_ selection: BookSelection)
            → BookPlaybackController.shared.chapterText(for:chapterIndex:)
            → SelectionOffsetMapper.speechOffset(blockText:blockOffset:…),
              falling back to the selected text alone
            → player.playFrom(text, at: offset, book: SpeechPlayer.BookPlaybackRef(…))
  BookSelection (BookWebView.swift:11): selectedText, blockText, blockOffset
  (a UTF-16 offset into blockText). This is the contract to feed.

THE WEB SIDE — App/Sources/Views/BookWebView.swift (1345 lines)
   119   makeUIView
   125   the "snsel" script-message handler
   130-134  selectionScript, injected .atDocumentEnd into EVERY frame
         (forMainFrameOnly: false)
   136-151  the native "pages" pipeline: for a document book that does not
         render with foliate, each chapter is the TOP-LEVEL document
   183-200  the menu: a UIEditMenuInteraction (186) on a clear ANCHOR view
         with isUserInteractionEnabled = false (184), pinned to the webview.
         A long-press on a LINK must still reach WebKit, so the interaction
         stays OFF the webview itself.
   204   the shell (epub.js or foliate) is loaded as the TOP document
   294   Coordinator: WKURLSchemeHandler, WKScriptMessageHandler,
         UIEditMenuInteractionDelegate
   555-599  the "snsel" branch (556) → handleSelectionMessage (580)
   601-609  presentSelection(_:)
   623-639  presentSelectionMenu(at:): the page's rect is VIEWPORT-relative;
         it is moved by the scroll offset and the safe-area inset, converted
         into the webview, and presented through a UIEditMenuConfiguration
   650-700  the three editMenuInteraction(_:…) methods — the menu itself
  1211-1344  selectionScript, the JavaScript:

  WHAT THE SCRIPT DOES (line numbers inside the script)
   • 1311-1318  on `contextmenu` with a live, non-link selection it calls
                preventDefault(). WebKit's own callout is suppressed, so the
                native menu is the ONLY menu — which is why it carries Copy.
   • 1321-1335  the block text and offset, and the selection's rect in ITS
                OWN viewport; then report().
   • 1263-1282  report(): a TOP window posts straight to native. A FRAME
                asks its parent for the iframe's offset ONCE, waits 25 ms,
                adds whatever came back, and posts ANYWAY — "a menu in the
                wrong place beats no menu".
   • 1243-1261  the offset responder. It is installed ONLY in a window that
                has a parent — `if (window.parent && window.parent !==
                window)` — and it finds the asking frame with
                document.querySelectorAll('iframe') (1249): light DOM only.

  WHAT FOLLOWS FROM THE CODE — this corrects the older handoff
   1. THE RESPONDER IS NEVER INSTALLED IN THE TOP WINDOW. Both shells are
      the top document (204), and their section iframes are that document's
      DIRECT children — checked: the epub.js page is `<div id="viewer">` with
      no iframe of its own and renders into it (epubjs/reader.js:213); the
      foliate view is appended to document.body (sn-shell-ios.js:608-609).
      So for a book in EITHER shell, a section's request is answered by
      nobody — and the menu goes up at a ZERO offset: the frame-relative
      rect, read as if the iframe sat at the webview's origin. (The relay
      can only ever answer a frame nested two levels deep, and neither
      shell has one.)
      So "make the lookup shadow-root aware" — the old handoff's whole fix
      — changes NOTHING on its own: for a top-level shell that lookup
      never runs.
   2. THE FOLIATE IFRAMES ARE INVISIBLE TO THAT LOOKUP, even once the
      responder is installed in the top window. Each section is an iframe
      (App/Resources/foliatejs/paginator.js:753) inside the paginator's
      OPEN shadow root (paginator.js:1534), which sits inside the view's
      OPEN shadow root (view.js:225; the renderer is appended at 279).
      The roots are OPEN — verified — so element.shadowRoot reaches them,
      and a recursive walk can find the iframes.
   3. THE FOLIATE IFRAMES ARE SAME-ORIGIN with the shell:
      sandbox="allow-same-origin allow-scripts" (paginator.js:804), loaded
      by srcdoc (906) or a blob src (908). So a foliate frame can locate
      ITSELF: window.frameElement, its getBoundingClientRect(), chained
      upward while window.parent !== window — no relay needed.
      The epub.js frames are a different HOST of the custom scheme (the
      comment at 1226-1233 says cross-origin), so they cannot; for those
      the parent has to answer.

  WHAT IS UNKNOWN — nobody has watched it on a device
   • which failure the reader sees today in an epub or a foliate book: a
     menu in the wrong place (what the code predicts), no menu at all, or
     WebKit's own menu on top of ours;
   • whether presentEditMenu(with:) presents from an anchor whose
     isUserInteractionEnabled is false (184). A programmatic presentation
     should not need hit-testing — that is reasoning, not a test;
   • whether the user script reaches a sandboxed srcdoc / blob: frame on
     iOS 18's WebKit (forMainFrameOnly: false says it should);
   • whether `contextmenu` fires for a text-selection long-press inside
     those frames on iOS 18.
  Fix what the code proves (1-3), and make the fix hold up under EACH of
  the unknowns. Do not bet it on one of them.

  THE SHAPE OF THE FIX
   (a) install the offset responder in the TOP window as well — the guard
       at 1243 is what keeps it out — and make its lookup walk OPEN shadow
       roots, so a parent can answer for foliate's nested frames;
   (b) in a SAME-ORIGIN frame, skip the relay: window.frameElement, its
       rect, chained to the top;
   (c) a selection in the TOP-LEVEL document keeps posting its rect as it
       does today (the native "pages" pipeline, 136-151);
   (d) the PDF reader — below.

  THE PDF READER — App/Sources/Views/BookPDFReaderView.swift (1185 lines)
    954   private struct BookPDFView: UIViewRepresentable
    976   let pdfView = PDFView()
   There is NO menu of ours anywhere in this file: no
   UIEditMenuInteraction, no UIMenu, no "Read from here". The reader gets
   PDFKit's own selection menu, which cannot start the voice.
   What already exists to build on — read these before designing:
   • the read-along surface already starts the voice from an offset in the
     PLAYING chapter's text: 428-447, onTapParagraph →
     player.playFrom(player.activeSpeechText ?? "", at: offset, book:
     SpeechPlayer.BookPlaybackRef(… chapterIndex: chapterForCurrentPage)).
     The PDF "Read from here" is the same call with the selection's offset.
   • the PDF's speech text is cached PER CHAPTER —
     BooksStore.speechTextURL(book, chapterIndex:) — with a page-offset
     sidecar, BooksStore.speechTextOffsetsURL(…): a [PdfPageOffset] (page
     + a UTF-16 offset into that chapter's speech text —
     Packages/SpeechLogic/Sources/SpeechLogic/PdfText.swift:22). It is
     loaded for read-along at 885-900.
   • chapters are page ranges (startPage / endPage, e.g. 277) and the page
     on screen is `currentPage`.
   So a PDFSelection maps like this: its page → the chapter and the page's
   start in the speech text (the sidecar) → the selection inside the page
   (SelectionOffsetMapper, with the page's text as blockText) →
   player.playFrom, exactly as readFromHere does.
   NOT RESEARCHED: how to PRESENT a menu over a PDFSelection. A PDFView is
   not a UITextView, so textView(_:editMenuForTextIn:suggestedActions:) does
   not apply. PDFView does know its selection (currentSelection,
   selection(for:) at a point, bounds(for:)), so the BookWebView pattern — a
   UIEditMenuInteraction on an overlay that does not intercept touches,
   presented when a live selection exists — SHOULD carry over.
   Read the PDFKit headers before trusting that sentence.

  TEST THE SCRIPT BEFORE CI — the repo already does this for its page
    scripts. Scripts/test-html-to-markdown.js loads a page script into a
    node vm context with a minimal stand-in DOM and asserts on it (58
    assertions). selectionScript's frame logic is testable the same way:
    stand-ins for window, document, getSelection and postMessage, then
    (1) a frame directly under the top window, (2) a frame two levels deep,
    (3) a same-origin frame reached through frameElement. With today's
    script, case (1) must come back with a zero offset — claim 1,
    demonstrated. With the fix, with the iframe's offset. That is the
    house rule "new pure logic gets unit tests", applied to JavaScript.
    (If your harness has a browser tool, the same script can also be run
    in a real engine against a mock of the foliate structure. That proves
    the DOM logic and nothing about iOS WebKit — say so in the log.)

  API FACTS THAT HAVE ALREADY COST A CI RUN (do not re-learn them):
   • UIMenuElement.title is a NON-optional String. It is UIMenu's own title
     that is optional.
   • UIEditMenuInteraction presents through a CONFIGURATION:
     UIEditMenuConfiguration(identifier:sourcePoint:) + presentEditMenu(with:).
     The menu comes from
     editMenuInteraction(_:menuFor:suggestedActions:) — APPEND UIActions to
     suggestedActions; never replace them.
   • UIContextMenuInteraction cannot present a menu programmatically.
   • Never UIMenuController.shared.menuItems. It replaced the system menu
     for EVERY text view in the app, and that is what killed Copy in v1.8.2.

  Suggested commits:
    1. fix(reading): read from here in every book format
         BookWebView.swift (the script), the new test harness,
         BookPDFReaderView.swift
    2. PROGRESS_LOG: … [ci skip]
    3. docs(reading): …  (README.md, the bullet below)

=====================================================================
THE TRAP THE LAST TWO ROUNDS FELL INTO — WHAT A PARSE CHECK CANNOT SEE
=====================================================================
The notes round and the import round were each written without a compiler,
and it took three fix commits to make them build. Before you commit item 5,
re-read every new closure, initializer call and key path for exactly these:
  1. `self.` inside an ESCAPING closure when self is a class (SE-0269).
  2. Memberwise-initializer ARGUMENT ORDER. It is the declaration order, and
     Swift rejects a call that reorders the arguments.
  3. A function reference (`compactMap(SomeType.method)`) for a method with
     more than one parameter, or a defaulted one. It has to be a closure.
  4. Key paths into TUPLES (`\.1`). Not allowed.
  5. Optional chaining on a non-optional, or a misspelled property
     (`webview` against `webView`).
Then DISPATCH CI AT ONCE. Do not stack a second round on an unbuilt one.

And one more, from this round, about the tools themselves:
  6. When a tool tells you WHY it failed, read its source before building a
     theory. The gate's "C language in tests is not yet supported" warning
     was explained ("SwiftPM skips test targets that depend on C") instead
     of read, a second manifest was written for it, and the run came back
     with the same warning: SwiftPM's rule is about an EMPTY test module,
     which the gate's own bug had created. Two runs and a wrong paragraph
     in the log. The source was one curl away.

=====================================================================
OWED WRITING, IN ORDER
=====================================================================
  1. The PROGRESS_LOG entry for item 5 — its own `PROGRESS_LOG: … [ci skip]`.
  2. README.md, the "Read from here" bullet under "What's new in v1.8.3"
     (lines 61-63). It says "in a book's reader (epub, mobi/azw3/fb2/rtf/
     html)" TODAY. Whether that is true for the foliate formats is the
     first UNKNOWN of ITEM 5 — and the code says the offset relay cannot
     work for any section frame, in any format. Item 5 is what makes the
     sentence true. Add PDF once (d) works.
  3. The FINAL PROGRESS_LOG entry: the green run id and the artifact path of
     the build WITH item 5. (The log already records, in 7cf085d, that
     47556427795 was the first green build in twelve days. Say only whether
     the item-5 build was green on its first run.)
  4. Optional, in the last docs commit: delete the superseded handoff files.

=====================================================================
HOUSE RULES
=====================================================================
- Commit style: `fix(scope): short imperative subject` / `feat(scope): …`,
  then a SEPARATE `PROGRESS_LOG: … [ci skip]` commit. Every non-obvious
  decision gets a WHY comment. New pure logic goes into
  Packages/SpeechLogic WITH unit tests.
- Do NOT tag, do NOT release. The user's ask for an IPA authorizes commit +
  push + a CI dispatch. Nothing more.
- NO SUBAGENTS — the user asked for the work to be done directly. Git is
  fine in the main session.
- CI is the ONLY app-target build gate (no Swift/Xcode for the app here).
- PUSH after committing: `git push origin batch-c-d-session`.
- CI DOES NOT RUN ON A PUSH to this branch. The workflow triggers on pushes
  to main and sage-upgrades only, plus workflow_dispatch. So, every time:
       gh workflow run build.yml --ref batch-c-d-session
  and find the run by the head SHA:
       gh run list --workflow build.yml --branch batch-c-d-session --limit 3 \
         --json databaseId,status,conclusion,headSha,createdAt
     (`gh run list --commit <sha>` also works on this gh, 2.45.0.)
  A new dispatch CANCELS a run in flight on the same branch. Never dispatch
  over a run whose result you still want.
- To wait for a run, do NOT use `gh run watch`. It exited twice this round
  on a network hiccup while the run was still going. Poll instead, in the
  background (a build is 9 to 18 minutes):
       until [ "$(gh run view <id> --json status --jq .status)" = "completed" ]; do
         sleep 20; done
- `gh` itself flakes on this box (TLS handshake timeouts). A failed call is
  not a failed run: retry it three times before you believe it.

READING A FAILED RUN. `gh run view --log` flaked three times this round
(a TLS handshake timeout, or an empty file). The artifact is reliable:
     rm -rf /tmp/bl && mkdir -p /tmp/bl
     gh run download <run-id> -n build-log -D /tmp/bl
     grep -nE "error:" /tmp/bl/archive.log | grep -v "warning:" \
       | sed 's|/Users/runner/work/speechnotes-ios/speechnotes-ios/||' | sort -u
For the logic tests: `-n logic-tests-log`, then
`grep -n "error:" logic-tests.log`. The totals are the last
"Executed N tests" lines — 734 in the full macOS suite.

=====================================================================
VERIFICATION ON THIS BOX
=====================================================================
- ./Scripts/logic-subset-gate.sh — the package gate, in a docker swift:6.0
  container (the image is already on this box): the Linux-compatible
  pure-logic subset of the package. Expected, today:
       GATE: 205 tests, 0 failures, in 1 test bundle (0m35s)
       GATE: GREEN — all 6 kept test classes ran
  It cannot type-check UIKit, and it does not run the tests that need
  Apple frameworks (EpubTests needs the zip reader, which needs
  Compression). It is a pre-filter for CI, never a substitute.
  To widen it: add a test file to KEEP_TESTS and every source it needs to
  KEEP_SOURCES, in the script. The gate refuses to run on a name that
  matches no file.
  It seeds SPM's cache from Packages/SpeechLogic/.build (untracked). If
  that directory is ever cleaned, the next run must fetch swift-cmark over
  this box's connection — slow, and it needs the network.
- SYNTAX CHECK for the app target (the real gate is CI):
     docker run --rm -v "$PWD/App/Sources":/src:ro -w /tmp swift:6.0 \
       swiftc -parse /src/Views/BookWebView.swift /src/Views/BookReaderView.swift \
       /src/Views/BookPDFReaderView.swift
  (-parse resolves no imports; exit code 0 = clean. It sees NONE of the
  five Swift traps above, and nothing can be typed-checked here.)
- node Scripts/test-html-to-markdown.js        → 58 passed
- node Scripts/test-reader-mode-extraction.js  → 14 passed
- The feed conversion script, outside a device (syntax only):
     node Scripts/extract-feed-conversion-js.js /tmp/convert.js \
       && node --check /tmp/convert.js

=====================================================================
THE FINISH LINE
=====================================================================
  1. Item 5 done: the script (a-c), its node test, and the PDF menu (d) —
     parse-checked, self-reviewed against the six traps.
  2. Local gates green: the package gate (205), the two node harnesses.
  3. The log entry for item 5 and the README bullet. Commit. Push.
  4. Record the head SHA → `gh workflow run build.yml --ref
     batch-c-d-session` → find the run by headSha → poll it.
     If it fails: the logs (the artifact recipe), fix, commit, push, dispatch.
  5. Green → confirm the artifact's name, then download INTO ITS OWN
     DIRECTORY, so the build of record is not overwritten:
       gh api repos/thesagezm/speechnotes-ios/actions/runs/<id>/artifacts \
         --jq '.artifacts[].name'
       gh run download <id> -n SpeechnotesIOS -D dist/run-<id>
     → verify the IPA. The Python lines are flush left ON PURPOSE — an
       indented -c program fails with IndentationError — so copy them as
       they are. It printed, for the build of record:
       `com.speechnotes.ios 1.8.3 49 18.0 Payload/Speechnotes.app/Info.plist`
python3 -I -c "import plistlib, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
n = [x for x in z.namelist() if x.endswith('.app/Info.plist')]
assert len(n) == 1, n
p = plistlib.loads(z.read(n[0]))
print(p['CFBundleIdentifier'], p['CFBundleShortVersionString'], p['CFBundleVersion'], p['MinimumOSVersion'], n[0])" dist/run-<id>/SpeechnotesIOS.ipa
  6. The final PROGRESS_LOG commit: the run id and the artifact path.
  7. Report to the user: the IPA path, the run id, what changed, and the
     device-test list below.

THE DEVICE-TEST LIST (only a device can confirm these)
  * ITEM 5: long-press a passage in an epub, in a mobi / fb2 / rtf / txt
    (foliate), and in a PDF → OUR menu, with "Read from here" + Copy,
    sitting ON the selection (not at the top of the page), and the read
    starts at the selected word. Long-press a LINK → the LINK menu
    survives. For each of those, note what the menu did BEFORE the fix if
    the user still has build 47556427795 — that answers the first UNKNOWN.
  * ITEM 6: open a note in the reading view → the "Edit" button is obvious;
    tap it → the keyboard comes up and the caret is at the end → type
    immediately (NO second tap into the text). In the editor, long-press a
    word → Cut/Copy/Paste AND "Play from selection" (always there, greyed
    when playback is running). Select a word, tap Bold → the selection
    survives and the caret lands after the inserted text. In the reading
    view, long-press a paragraph → Copy AND "Read from here". Change the
    reading size or the theme → the selection does not vanish.
  * ITEM 4: import a web article → it arrives in ONE pass (no 40 s wait),
    with its IMAGES visible immediately, and still there offline after a
    reopen. Import an RSS / Atom / JSON-feed URL → ONE note with every
    entry, each entry's title, date and body, and the feed's images. A feed
    that only carries summaries gets the full article text for (up to 6 of)
    its entries. A paywalled page SAYS so in the note.

=====================================================================
FLAGS — WHAT IS NOT KNOWN AT HANDOFF
=====================================================================
  1. As far as this session knows, the IPA of record has not been installed
     on a phone: items 4 and 6 have been BUILT, not tried. The ITEM 4 and
     ITEM 6 lists above belong to THAT build; the user can start on them
     while you do item 5.
  2. Item 5's failure shape on a device is unknown, and so is whether the
     menu presents at all from a non-interactable anchor (ITEM 5, "WHAT IS
     UNKNOWN").
  3. The feed path has never run on a device. Its JavaScript is proven in
     a desktop browser engine, not in WebKit; the Swift around it is not
     proven at all.
  4. The import's inline image capture (20 s budget, 6 at a time) has never
     run against a slow CDN on a phone.
  5. Item 5's PDF menu approach is unresearched (ITEM 5, "NOT RESEARCHED").
  6. /tmp ON THIS BOX DOES NOT SURVIVE THE NIGHT. Keep anything the next
     round needs IN THE REPO. The gate script and the feed-JS extractor are
     tracked for exactly that reason.
