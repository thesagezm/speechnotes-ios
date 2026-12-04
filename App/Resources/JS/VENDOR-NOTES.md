# Vendored JavaScript for web/HTML article import

Everything the article-import webview injects is bundled here — the import
path works fully offline, no CDN, per the app's offline rule. (Fetching the
ARTICLE itself is of course a network operation; nothing around the
extraction pipeline phones home.)

| File | Source | Version | License |
|---|---|---|---|
| `readability.js` | https://cdn.jsdelivr.net/npm/@mozilla/readability@0.5.0/Readability.js (mozilla/readability) | 0.5.0 | Apache-2.0 (banner kept in file) |

Downloaded and vendored 2026-10-24, byte-identical to upstream so a future
refresh is a plain diff.

`html-to-markdown.js` is NOT vendored — it is a first-party file (the
content-DOM → markdown walker; pipeline and tests in
`Docs/WEB-ARTICLE-IMPORT.md`). It sits beside the vendored file only
because it rides the same injection path. Its link resolver takes a BARE
relative path ("story", "../a/b") as a page-relative URL — feeds are full
of them, and degrading one to plain text silently de-links half an entry —
while `javascript:`/`mailto:`/absolute-but-not-http(s) still degrade. The
http(s)-only rule is enforced by the URL constructor's protocol check.

`bpc.en.user.js` / `bpc_func.js` (Bypass-Paywalls-Clean 4.4.7.x) were
REMOVED on 2026-12-04 with the bypass pass itself: the script never produced
a usable result on most sites and cost a second full webview pass on every
import. Their rows are kept out of this table on purpose — the next person
to reach for "just add a paywall bypass back" should find no trace to
re-vendor, and `Docs/WEB-ARTICLE-IMPORT.md` the reason.
