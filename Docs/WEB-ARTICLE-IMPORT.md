# Web article import — the formatting pipeline

v1.8.x. Companion to `WebArticleService.swift` (the passes and the feed path),
`App/Resources/JS/html-to-markdown.js` (the walker), `FeedParser.swift` (the
package) and the ShareExtension target (the share sheet).

## Why articles used to import as one flat paragraph

The extraction always ran Readability correctly — but consumed only
`parsed.textContent`, which is the article with every structure stripped to
newline-separated prose. Headings, lists, blockquotes, tables and — the
worst loss — the article's own hyperlinks never survived the trip, no
matter how well the note rendered.

## The pipeline now

1. **Fetch** — one `URLSession` pass, mobile-Safari UA (plenty of CDNs 403
   the default one). A page larger than 3 MB / 200 k chars is an app shell
   or a download, not an article.
2. **Route** — a FEED is a feed, never a page to scrape (FEED-FIRST, the
   first rule of every good reader): `FeedParser.isFeed(contentType:data:)`
   reads the header, `looksLikeFeed(_:)` the first bytes, because servers
   mislabel feeds more often than they mislabel pages. A feed goes to the
   feed path (below). Everything else continues.
3. **Extract** — Readability on the fetched HTML inside a headless
   `WKWebView` (`loadHTMLString`). NOTE: `content` is an HTML STRING in
   @mozilla/readability (the default serializer is `el.innerHTML`) — the
   extraction JS re-parses it with DOMParser before walking. Handing the
   string straight to the walker once produced zero markdown on every real
   page (the mock suite passed because its fake parse returned a node).
4. **Walk** — `html-to-markdown.js` flattens that DOM to the GFM subset the
   app renders/speaks: headings (shifted down one level — the note's first
   line IS the headline), paragraphs, `<br>` line breaks, links
   (http(s)-only, resolved against the page base — including BARE relative
   paths like "story", which feeds are full of; `javascript:`/`mailto:`/
   relative-with-no-base degrade to text), bold/italic/strike, inline code,
   fenced code blocks (language class on `<pre>` or `<code>`), nested lists
   + GFM task checkboxes, blockquotes, pipe tables, `---`, images —
   `data-src`/`data-lazy-src`/`data-original` before a placeholder `src`,
   `srcset`/`data-srcset` largest-candidate fallback, `<picture>` resolved to
   ONE image (the `<img>` inside, else a `<source>` srcset) — junk paragraphs
   dropped whole ("Advertisement", caption toggles), figure captions as
   italics, definition lists as bold-term paragraphs. Markdown significators
   in the article's own text are backslash-escaped, and a leading heading
   equal to the article title is dropped (the note's title line already
   carries it).

   A walker bug can only cost formatting, never the article: the Swift side
   keeps the markdown only when it plausibly covers the same text
   (`markdown.count >= max(40, text.count / 3)`), else imports the plain
   textContent.
5. **Rendered fallback** — only for JS app shells, and only when the fetch
   found nothing: a plain webview load, extract from the live DOM. The last
   pass, not the second one.
6. **Capture the images** — see below. INLINE, at import time.
7. **Import** — `fetched.markdown ?? fetched.text` becomes the note body
   (URL shares, clipboard links, drag & drop, the scheme, local .html
   files). The first article import flips `renderMarkdown` on **only if the
   user never touched the setting** — an explicit off stays off. TTS /
   read-along strip the sigils through `MarkdownText.plainText` as with any
   markdown note.

If every pass fails the link is saved with "Couldn't fetch the article —
saved the link instead". The old regex tag-stripper fallback
(`ImportService.legacyWebsiteText`) is GONE: its output was the "bad format"
the device report kept naming.

## The paywall bypass is gone

`PaywallBypass` injected Bypass-Paywalls-Clean (a userscript, 4.4.7.x, with
its own GM bridge) into an ephemeral webview and re-loaded the page through
it — on EVERY import, while the toggle was on by default. It produced a
usable article on a minority of sites and lost to the direct result on most
of the rest, while doubling the import's wall-clock time. The files
(`PaywallBypass.swift`, `bpc.en.user.js`, `bpc_func.js`), `Route.bypass`,
`Route.legacyStripped`, `Options.allowBypass`, the `bypassResultWins`
comparison, the `bpcFetch` handler and the whole GM bridge are deleted. A
pass that costs 100 % and helps 10 % is not a fallback, it is a tax.

**`PaywallHeuristics` stays — as the DIAGNOSTIC.** It still runs on every
page, and it now sets `WebArticle.paywalled`; the note gains
"> This article looks paywalled — only what was public was captured." A
teaser presented as the article is a lie the reader discovers at the
paywall; a teaser that SAYS so is a fact. Defeating the wall is gone;
admitting it is not.

## The timings

The windows used to be sized for the bypass pass, whose reloads had to be
waited out. Without it a plain article is ready long before they close:

| Bound | Now | Was | Why |
|---|---|---|---|
| Request timeout (session + per-request) | 15 s | 20 s | nothing re-loads the page any more |
| `settleQuiet` | 1.5 s | 2.5 s | after the last navigation event |
| `settleCap` | 10 s | 20 s | the settle window's ceiling |
| `extractionTimeout` | 8 s | 15 s | the claim-guarded race below |
| `conversionQuiet` | 0.8 s | — | the feed's batch conversion |

`WKWebView.evaluateJavaScript` has **NO internal timeout**. A page suspended
in the background (app backgrounded mid-import) never answers the extraction
call, the pipeline never returned, and `isFetchingArticle` stayed true —
every later import was refused with "Already fetching an article…" until
relaunch. The extraction still races the JS answer against a claim-guarded
continuation (WebKit's completion handler and a detached timeout, exactly
one resume wins), so every import terminates. Abandoning the call after its
bound WebKit cannot cancel is what keeps a backgrounded import from wedging
the importer permanently; the webview is torn down right after.

## Feeds → ONE note

`FeedParser` (package, 24 tests) reads RSS 2.0, Atom, RSS 1.0/RDF and JSON
Feed; `maxEntries = 100`; up to **6** teaser-only entries get their own page
fetched (3 at a time) for the FULL text — the third rule of the good
readers. The three rules, all of them now honoured:

1. **FEED-FIRST** — never scrape a feed URL as a page.
2. **OWN THE IMAGES** — captured with the article's referer (below).
3. **EXTRACT FULL CONTENT** — a feed carrying only summaries still reads
   like the article.

The note is: the FEED's title as the note title, then per entry
`## Title`, the date (the reader's own locale), the entry link, the body.
The bodies are converted by the SAME `html-to-markdown.js` walker, in ONE
call: `convertExtract` builds a `DOMParser` document per entry, injects a
`<base href>` pointing at the ENTRY's own URL (so a relative image resolves
against the entry, not the feed) and runs the walker. A page fetched for its
full text goes through Readability first, then the walker.

Two parser bugs cost real time and are worth remembering: RSS 2.0 items are
never found unless the parser walks INTO `<channel>`, and HTML bodies lose
their tags unless the XML tree rebuilds raw children as markup. Both are
covered by tests.

## The images are ours at import time

`RemoteImageStore.cacheImages` downloads the markdown's images into the
URL-keyed disk cache **during the import** — ~6 concurrently, 15 s each,
60 images and 8 MB each capped, 20 s budget — with the ARTICLE's `Referer`
and the mobile-Safari UA. Without it the preview asked for the same images
lazily and referer-less, so every hotlinked picture became a 403 placeholder
and the note looked empty until you were online on the publisher's site.

The budget stops NEW work, not work in flight — a slow CDN must not hold an
import hostage, and the note still imports without its pictures. The
ordinary "image typed into a note" path stays **https-only** (`allowHTTP` is
scoped to this capture on purpose).

## The share sheet (native installs only)

The `ShareExtension` target (bundle `com.speechnotes.ios.Share`) appears
for pages (public.url) and text. It holds no data of its own and needs no
App Group (free-account SideStore provisioning): it hands off through the
`speechnotes://import?url=…` / `speechnotes://…?text=` schemes the app has
handled since v1.4. The open goes `NSExtensionContext.open` first, then
the responder-chain `openURL:`; when neither works the sheet says so and
copies the payload for "⋯ → New note from clipboard".

LiveContainer cannot host extensions — inside LC the app simply never sees
the share sheet, and the extension-free channels (clipboard, drag & drop,
scheme, BookDrop, Open-In) remain the ways in. Embedded `.appex` copies
are ignored there; CI's framework verify step only inspects the main
binary, so the extension does not disturb the LiveContainer contract.

## Testing the walker

`Scripts/test-html-to-markdown.js` runs the walker against a minimal DOM
mock (the exact API surface it touches) — 58 assertions covering
headings/level-shift, title dedupe, inline markup, escaping, link
resolution classes (including bare relative paths), lists (nested,
ordered, task), quotes, fences, tables, images, dropped chrome, whitespace
discipline and the feed-entry shape (base = the ENTRY's url). CI runs it in
the logic-tests job (`node Scripts/test-html-to-markdown.js`); locally any
Node ≥ 18:

```
node Scripts/test-html-to-markdown.js
```

The mock deliberately mirrors only `nodeType`, `nodeName`, `childNodes`,
`nodeValue`, `getAttribute`, `hasAttribute` and `textContent` — if the
walker starts needing more DOM surface than that, extend the mock, not
the walker's assumptions.