import Foundation
import WebKit
import SpeechLogic

private extension String {
    /// The web view's OWN empty document: the page a real navigation
    /// starts from, and the only document a `loadHTMLString` without a
    /// base URL ever has.
    var isBlankDocument: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty || trimmed == "about:blank"
    }
}

/// One extracted web article — what a shared URL becomes before it lands
/// in a note. `route` names the pass that produced it, for the log and the
/// import toast.
struct WebArticle {
    let title: String
    let byline: String?
    let siteName: String?
    let excerpt: String?
    let text: String
    /// The same article as GFM markdown (Readability's content DOM walked
    /// by html-to-markdown.js): headings, emphasis, lists, quotes, tables
    /// and — the point — the page's own hyperlinks, which textContent
    /// flattens away. nil when the walker produced nothing usable; callers
    /// fall back to `text`.
    let markdown: String?
    let sourceURL: URL
    /// The page LOOKED walled: the heuristics found paywall markers and
    /// what was captured is the public part only. The import says so —
    /// a note that pretends to be the whole article is a lie the reader
    /// only discovers at the paywall.
    let paywalled: Bool

    enum Route: String {
        /// URLSession fetch, readability on the fetched HTML — the fast
        /// path most pages take.
        case fetchedHTML = "direct"
        /// Offscreen webview navigation, JS on (app-shell pages whose
        /// article only exists after render).
        case rendered
        /// A syndication feed, parsed as a feed and imported as ONE note.
        case feed
    }
    let route: Route

    init(
        title: String,
        byline: String?,
        siteName: String?,
        excerpt: String?,
        text: String,
        markdown: String?,
        sourceURL: URL,
        route: Route,
        paywalled: Bool = false
    ) {
        self.title = title
        self.byline = byline
        self.siteName = siteName
        self.excerpt = excerpt
        self.text = text
        self.markdown = markdown
        self.sourceURL = sourceURL
        self.route = route
        self.paywalled = paywalled
    }

    /// Strict shared-text → URL normalization used by the Notes importer.
    /// The parser lives in SpeechLogic; this wrapper keeps the share-sheet
    /// and clipboard call sites on this module's WebArticle type.
    static func url(in text: String) -> URL? {
        SpeechLogic.WebArticle.url(in: text)
    }
}

/// URL → article text, in two passes of increasing cost:
///
/// 1. DIRECT — plain URLSession fetch (Safari-ish UA), then Readability on
///    the fetched HTML inside a headless WKWebView (`loadHTMLString`). Most
///    pages finish here in one round-trip.
/// 2. RENDERED — a plain webview load for JS app shells, when the fetch
///    found nothing.
///
/// A FEED is neither: it is parsed as a feed (the `FeedParser` in the
/// package) and imported as ONE note — the feed's title, then every entry
/// as a section with its title, date and body. The good readers (Feeder,
/// ReadYou, CapyReader, Twine) all follow that rule, and the first of
/// their three rules is FEED-FIRST: never scrape a feed as a page.
///
/// The paywall BYPASS is gone (it never produced a usable result and cost
/// a second full webview pass on every import). What is left of it is the
/// DIAGNOSTIC: when the page looks walled, the import says so instead of
/// quietly handing over a teaser.
///
/// The service is used from background import tasks; WKWebView work is
/// hopped to the main actor internally (creation, delegate callbacks,
/// evaluateJavaScript all arrive on main — the settle loop reads state on
/// main only). Every await is bounded: the fetch by its request timeout,
/// the settle by its cap, and the final extraction JS by a claim-guarded
/// continuation race (Webkit's evaluateJavaScript has NO internal timeout,
/// so a backgrounded import must be able to abandon it).
final class WebArticleService {

    struct Options {
        /// Try the plain rendered pass before giving up (JS app shells).
        var allowRenderedFallback = true
    }

    static let shared = WebArticleService()

    /// Same caps the historical website importer used: a page beyond this
    /// is an app shell or a download, not an article. fileprivate — the
    /// harness class in this file shares them.
    fileprivate static let maxPageBytes = 3 * 1024 * 1024
    fileprivate static let maxTextChars = 200_000

    /// Settle windows: how long a PARSED page is given for its own scripts
    /// before it is read, and the hard stop for a pass. WHEN a page is
    /// ready is not a clock's call — that is ArticleSettle's (in the
    /// package, with its tests); the clocks only bound what a page cannot
    /// report about itself.
    ///
    /// The cap is longer for a real navigation than for HTML already in
    /// hand: a first byte can take seconds to arrive (measured,
    /// 2026-12-12: 6 s and 13 s for two magazine pages), and a bot check
    /// needs a few seconds to clear.
    private static let settleQuiet: TimeInterval = 1.5
    private static let settleCap: TimeInterval = 10
    private static let renderedCap: TimeInterval = 20
    /// How long a bot-check page is given to clear before it is taken for
    /// a block page and the import gives up on it.
    fileprivate static let interstitialGrace: TimeInterval = 6
    /// Hard bound on one readiness probe (the settle poll). Short on
    /// purpose: a probe is a few statements, and a hung one must not stall
    /// the poll for the length of the extraction bound.
    fileprivate static let probeTimeout: TimeInterval = 2
    /// The batch conversion (a feed's entry bodies) loads a blank page and
    /// runs one JS call: it needs a shorter window than a real navigation.
    private static let conversionQuiet: TimeInterval = 0.8
    /// Hard bound on the final extraction JS call. WKWebView's
    /// `evaluateJavaScript` has NO internal timeout: if the app is
    /// backgrounded mid-import, page JS is suspended and the call can hang
    /// forever — the pipeline never returns, the "Fetching…" toast outlives
    /// the app, and every later import is refused with "Already fetching an
    /// article…". Abandoning the call after this bound (WebKit offers no
    /// cancellation; the webview is torn down right after) is what keeps
    /// backgrounded imports from wedging the importer permanently.
    fileprivate static let extractionTimeout: TimeInterval = 8

    /// How many feed entries get the FULL article (their own page fetched
    /// and read) when the feed carries only a teaser. Bounded on purpose:
    /// each one costs a fetch plus a Readability pass.
    private static let maxFullTextEntries = 6
    /// How many entry pages are fetched at the same time.
    private static let pageFetchConcurrency = 3
    /// A feed note's body cap.
    private static let maxFeedBodyChars = 400_000
    /// Under this many characters the direct pass is treated as a
    /// SCRAP, not an article: the rendered pass is worth its extra
    /// seconds even when the direct pass "succeeded".
    private static let thinArticleChars = 400

    /// Entry dates, in the reader's own locale.
    private static let feedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private let fetchSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = [
            // Plenty of CDNs 403 the default URLSession UA; a mobile
            // Safari one is what the page would have seen in a browser.
            "User-Agent": RemoteImageStore.mobileSafariUserAgent,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
        ]
        return URLSession(configuration: config)
    }()

    // MARK: - Pipeline

    func article(from url: URL, options: Options = Options()) async -> WebArticle? {
        guard url.scheme == "http" || url.scheme == "https" else { return nil }

        // The direct fetch is allowed to FAIL. A page that refuses a
        // plain URLSession request (403/429 from bot protection, a cold
        // CDN edge, a dropped connection) is exactly the case the
        // RENDERED pass exists for — a real browser gets the page. The
        // old code returned nil the moment the fetch failed, so the
        // rendered pass was unreachable and the reader got the bare
        // link instead of the article. The fallback now runs for a
        // refused fetch as well as for a page Readability could not
        // read.
        //
        // NOT for a server that never answered. A web view would wait on
        // it for the same nothing, only for longer: this is the one
        // failure that is given up on here, at the fetch's own timeout.
        let outcome = await fetch(url)
        if case .silent = outcome { return nil }
        let fetched = outcome.page

        // FEED-FIRST: a feed is a feed, never a page to scrape. The
        // content type is the first signal, the first bytes the fallback
        // (servers mislabel feeds more often than they mislabel pages).
        if let fetched,
           FeedParser.isFeed(contentType: fetched.contentType, data: fetched.data),
           let feed = FeedParser.parse(data: fetched.data) {
            Log.shared.info("WebArticle: feed import (\(feed.format.rawValue), \(feed.entries.count) entries) — \(url.absoluteString)")
            let article = await importFeed(feed, sourceURL: url)
            await captureImages(for: article)
            return article
        }

        var article: WebArticle?
        if let html = fetched?.text, let parsed = await parse(html: html, baseURL: url) {
            // The heuristics stay as the DIAGNOSTIC: they say WHY a page
            // looks walled. They do NOT try to defeat it — the bypass is
            // gone — they only tell the reader that what follows is the
            // public part.
            let inspection = PaywallHeuristics.inspect(
                html: html,
                extractedTextLength: parsed.text.count
            )
            article = WebArticle(
                title: parsed.title,
                byline: parsed.byline,
                siteName: parsed.siteName,
                excerpt: parsed.excerpt,
                text: parsed.text,
                markdown: parsed.markdown,
                sourceURL: parsed.sourceURL,
                route: parsed.route,
                paywalled: inspection.paywalled
            )
            if inspection.paywalled {
                Log.shared.info("WebArticle: paywall signals (\(inspection.reasons.joined(separator: "; "))) — \(url.absoluteString)")
            } else {
                Log.shared.info("WebArticle: direct import (\(parsed.text.count) chars) — \(url.absoluteString)")
            }
        } else {
            Log.shared.info("WebArticle: readability found nothing in fetched HTML — \(url.absoluteString)")
        }

        if options.allowRenderedFallback {
            // Last resort for JS app shells — and for the pages the
            // direct fetch could not get at all. The rendered pass wins
            // when the direct pass produced NOTHING, and also when it
            // produced only a scrap (a cookie wall or a JS shell can
            // leave a heading and a nav bar behind): a real browser
            // usually sees the whole article there.
            let directIsThin = (article?.text.count ?? 0) < Self.thinArticleChars
            if article == nil || directIsThin {
                if let rendered = await render(url: url) {
                    let better = article == nil || rendered.text.count > (article?.text.count ?? 0)
                    if better {
                        Log.shared.info("WebArticle: rendered fallback import (\(rendered.text.count) chars) — \(url.absoluteString)")
                        article = rendered
                    }
                }
            }
        }
        await captureImages(for: article)
        return article
    }

    /// A local .html/.htm file saved from a browser: same Readability
    /// extraction, no fetch. Falls back to nil — the caller keeps the
    /// DocumentBook (HtmlBookParser) route then.
    func article(fromLocalHTMLFile url: URL) async -> WebArticle? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        guard data.count <= Self.maxPageBytes else { return nil }
        guard let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) else { return nil }
        return await parse(html: html, baseURL: nil)
    }

    // MARK: - Feeds

    /// A feed becomes ONE note: the feed's title, then every entry as a
    /// section — `## Title`, the date, and the body.
    ///
    /// The three rules of the readers that get feeds right (Feeder,
    /// ReadYou, CapyReader, Twine) are all here: FEED-FIRST (this
    /// function), OWN THE IMAGES (the images are fetched with the
    /// page's referer and cached, not left to a referer-less preview
    /// prefetch that the CDNs refuse), and the FULL CONTENT rule (an
    /// entry that carries only a teaser gets its own page fetched and
    /// read — bounded, because each one costs a fetch and a Readability
    /// pass).
    private func importFeed(_ feed: Feed, sourceURL: URL) async -> WebArticle? {
        let entries = Array(feed.entries.prefix(FeedParser.maxEntries))
        guard !entries.isEmpty else { return nil }

        // The entries whose feed body is only a teaser.
        let teaserIndices = entries.indices.filter {
            entries[$0].needsFullText && entries[$0].link != nil
        }.prefix(Self.maxFullTextEntries)

        // Their pages, fetched a few at a time.
        var pageHTML: [Int: String] = [:]
        if !teaserIndices.isEmpty {
            let links = teaserIndices.compactMap { entries[$0].link }
            let pages = await fetchPages(links)
            for (offset, page) in pages.enumerated() {
                guard let page, offset < teaserIndices.count else { continue }
                pageHTML[teaserIndices[offset]] = page
            }
        }

        // ONE webview pass: every entry body AND every fetched page turns
        // into markdown in a single JS call.
        var documents: [ConversionDocument] = []
        var slots: [Int] = []
        for (index, entry) in entries.enumerated() {
            documents.append(ConversionDocument(
                kind: .body,
                html: entry.bodyHTML,
                base: entry.link ?? sourceURL,
                title: entry.title
            ))
            slots.append(index)
        }
        for index in teaserIndices {
            guard let html = pageHTML[index] else { continue }
            documents.append(ConversionDocument(
                kind: .page,
                html: html,
                base: entries[index].link ?? sourceURL,
                title: entries[index].title
            ))
            slots.append(index)
        }
        let markdowns = await convert(documents: documents)

        // The entry's own body is the fallback; the fetched page's full
        // article wins when there is one.
        var bodyByEntry: [Int: String] = [:]
        for (position, markdown) in markdowns.enumerated() {
            guard position < slots.count else { break }
            let slot = slots[position]
            if documents[position].kind == .page {
                if !markdown.isEmpty { bodyByEntry[slot] = markdown }
            } else {
                bodyByEntry[slot] = markdown
            }
        }

        // The note body: one section per entry.
        var sections: [String] = []
        for (index, entry) in entries.enumerated() {
            let heading = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            var section = "## \(heading.isEmpty ? "Untitled" : heading)"
            if let date = entry.published {
                section += "\n\n*\(Self.feedDateFormatter.string(from: date))*"
            }
            if let link = entry.link {
                section += "\n\n[\(heading.isEmpty ? "Entry" : heading)](\(link.absoluteString))"
            }
            let body = (bodyByEntry[index] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                section += "\n\n" + body
            }
            sections.append(section)
        }
        let markdown = String(sections.joined(separator: "\n\n").prefix(Self.maxFeedBodyChars))
        guard markdown.count >= 40 else { return nil }

        let title = feed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return WebArticle(
            title: title.isEmpty ? (sourceURL.host ?? "Feed") : title,
            byline: nil,
            siteName: feed.link?.host,
            excerpt: nil,
            text: MarkdownText.plainText(markdown),
            markdown: markdown,
            sourceURL: sourceURL,
            route: .feed
        )
    }

    /// Fetches the entry pages a feed points at, a few at a time. The
    /// results keep the order of the URLs.
    private func fetchPages(_ urls: [URL]) async -> [String?] {
        var out: [String?] = []
        var index = 0
        while index < urls.count {
            let chunk = Array(urls[index..<min(index + Self.pageFetchConcurrency, urls.count)])
            // Each child task answers with its OFFSET as well as its page,
            // because a task group hands results back in completion order,
            // not submission order — the offset is what puts the pages back
            // in the order the feed listed them. The index is dropped HERE,
            // inside the group's closure, so the group itself answers in the
            // shape its caller wants: `[String?]`, one slot per URL.
            let pages = await withTaskGroup(of: (Int, String?).self, returning: [String?].self) { group in
                for (offset, url) in chunk.enumerated() {
                    group.addTask { (offset, await self.fetchPageHTML(url)) }
                }
                var results: [(Int, String?)] = []
                for await result in group { results.append(result) }
                // `.map { $0.1 }`, not `.map(\.1)` — a Swift key path cannot
                // index a tuple's elements.
                return results.sorted { $0.0 < $1.0 }.map { $0.1 }
            }
            out.append(contentsOf: pages)
            index += chunk.count
        }
        return out
    }

    /// One entry page, as HTML. nil when the page cannot be fetched or is
    /// too big to be an article.
    private func fetchPageHTML(_ url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await fetchSession.data(for: request) else {
            Log.shared.info("WebArticle: entry page fetch failed — \(url.absoluteString)")
            return nil
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }
        guard data.count <= Self.maxPageBytes else { return nil }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: - Fetch

    private struct FetchedPage {
        let data: Data
        let text: String?
        let contentType: String?
    }

    /// What the direct fetch came to, and what a failure means for the
    /// pass after it.
    private enum Fetched {
        case page(FetchedPage)
        /// Refused or dropped: the RENDERED pass may still get the page.
        case refused
        /// No answer at all before the timeout. A web view would wait on
        /// the same server for the same nothing, only for longer — the
        /// import gives up here.
        case silent

        var page: FetchedPage? {
            if case .page(let page) = self { return page }
            return nil
        }
    }

    private func fetch(_ url: URL) async -> Fetched {
        // The reader used to have to press "import" AGAIN for the page
        // that failed the first time — the importer saved the bare link
        // and stopped. A page that refuses one plain request often
        // serves the next one (a cold CDN edge, a rate limiter that
        // lets the retry through), so a TRANSIENT failure is retried
        // once here, inside the import.
        for attempt in 1...2 {
            switch await fetchOnce(url) {
            case .page(let page):
                return .page(page)
            case .silent(let reason):
                Log.shared.error("WebArticle: fetch \(reason) — \(url.absoluteString)")
                return .silent
            case .transient(let reason):
                Log.shared.error("WebArticle: fetch \(reason) — \(url.absoluteString)")
                guard attempt == 1 else { return .refused }
                // A short beat: a rate limiter needs a moment before it
                // serves the same URL again.
                try? await Task.sleep(nanoseconds: 500_000_000)
            case .permanent(let reason):
                Log.shared.error("WebArticle: fetch \(reason) — \(url.absoluteString)")
                return .refused
            }
        }
        return .refused
    }

    /// One direct request. The outcome says whether a retry could help.
    private enum FetchOutcome {
        case page(FetchedPage)
        /// A dropped connection, or a status a second try can plausibly
        /// get past (429, 5xx).
        case transient(String)
        /// No response at all before the request timeout.
        case silent(String)
        /// A status no retry changes (404, 403, 410 …).
        case permanent(String)
    }

    private func fetchOnce(_ url: URL) async -> FetchOutcome {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetchSession.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            return .silent("timed out")
        } catch {
            return .transient("failed")
        }
        guard let http = response as? HTTPURLResponse else { return .transient("failed") }
        guard (200..<300).contains(http.statusCode) else {
            let transientStatuses: Set<Int> = [408, 425, 429, 500, 502, 503, 504]
            let reason = "status \(http.statusCode)"
            return transientStatuses.contains(http.statusCode) ? .transient(reason) : .permanent(reason)
        }
        guard data.count <= Self.maxPageBytes else {
            // Too big is too big: the rendered pass is the way past it.
            return .permanent("page too large (\(data.count) bytes)")
        }
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
        return .page(FetchedPage(
            data: data,
            text: text,
            contentType: http.value(forHTTPHeaderField: "Content-Type")
        ))
    }

    // MARK: - Passes

    /// Readability on HTML we already hold — the DIRECT pass. No page
    /// navigation. The real baseURL is set so Readability resolves the
    /// article's relative links; subresources the text never needed are
    /// not worth blocking on, and the settle window bounds the whole pass.
    private func parse(html: String, baseURL: URL?) async -> WebArticle? {
        let pass = await MainActor.run {
            HeadlessArticlePass(quiet: Self.settleQuiet, cap: Self.settleCap)
        }
        return await pass.extract(
            load: { webview in
                webview.loadHTMLString(html, baseURL: baseURL)
            },
            route: .fetchedHTML,
            sourceURL: baseURL
        )
    }

    /// A real navigation — for JS app shells whose article only exists
    /// after the page runs, and for the pages the plain fetch could not
    /// get. It gets the longer cap: it waits for a first byte.
    private func render(url: URL) async -> WebArticle? {
        let pass = await MainActor.run {
            HeadlessArticlePass(quiet: Self.settleQuiet, cap: Self.renderedCap)
        }
        return await pass.extract(
            load: { webview in
                webview.load(URLRequest(url: url))
            },
            route: .rendered,
            sourceURL: url
        )
    }

    /// The batch conversion (a feed's entry bodies and the pages fetched
    /// for their full text) — ONE webview, ONE JS call.
    private func convert(documents: [ConversionDocument]) async -> [String] {
        guard !documents.isEmpty else { return [] }
        let pass = await MainActor.run {
            HeadlessArticlePass(quiet: Self.conversionQuiet, cap: Self.settleCap)
        }
        return await pass.convert(documents: documents)
    }

    // MARK: - Images

    /// The images the imported body names, fetched NOW with the page's own
    /// referer and a browser user agent, and cached on disk.
    ///
    /// WHY: the preview's prefetch fetches referer-less, and most
    /// publisher CDNs answer that with 403 — the imported article arrived
    /// with broken-image glyphs. Catching them at import time means the
    /// preview renders from the disk cache (no second request, no 403), and
    /// the images survive a reopen offline.
    private func captureImages(for article: WebArticle?) async {
        guard let article, let markdown = article.markdown else { return }
        await RemoteImageStore.cacheImages(in: markdown, referer: article.sourceURL)
    }
}

// MARK: - Feed conversion documents

/// One document the batch conversion turns into markdown: either a feed
/// entry's own body (HTML) or the entry's page, fetched whole.
struct ConversionDocument {
    enum Kind: String {
        /// A feed entry's body — HTML, walked as it stands.
        case body
        /// The entry's own page — HTML, read for its article.
        case page
    }
    let kind: Kind
    let html: String
    /// The page the HTML came from: relative links and images resolve
    /// against it.
    let base: URL
    /// The entry's title — a body that opens with the same heading does
    /// not print it twice.
    let title: String
}

// MARK: - Headless webview pass

/// What one bounded JS call came to.
private enum EvalOutcome {
    case value(Any?, Error?)
    case timedOut
}

/// Resume-exactly-once guard: WebKit's callback and the timeout task race
/// from different threads.
private final class OnceClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// One offscreen WKWebView, its navigation delegate, and the extraction
/// scripts. Not a long-lived object: built per pass, torn down when
/// `extract` returns.
///
/// Settle model: the poller reports every navigation event to
/// `ArticleSettle` and asks the PAGE what is in view (the readiness
/// probe); the state machine says when the page may be read — once the
/// document in view is PARSED and has then had `quiet` seconds for its own
/// scripts, or at the `cap`. The decision is the machine's (it lives in
/// the package, with its tests); this class only reports. Extraction then
/// runs Readability against a CLONE of the live DOM, so the page is not
/// mutated by the extraction itself.
private final class HeadlessArticlePass: NSObject, WKNavigationDelegate {

    private let webView: WKWebView
    /// WHEN the page may be read. Touched on main only, like the webview.
    private var settle: ArticleSettle

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The Readability.js source is shared by every pass; load once.
    private static let readabilitySource: String? = {
        guard let url = Bundle.main.url(forResource: "readability", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8), !source.isEmpty else {
            Log.shared.error("WebArticle: readability.js missing from bundle — article extraction degraded")
            return nil
        }
        return source
    }()

    /// The content-DOM → markdown walker (html-to-markdown.js). Loaded once;
    /// when missing, articles import as plain textContent — the pre-1.9
    /// behavior — instead of failing.
    private static let markdownWalkerSource: String? = {
        guard let url = Bundle.main.url(forResource: "html-to-markdown", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8), !source.isEmpty else {
            Log.shared.error("WebArticle: html-to-markdown.js missing from bundle — articles import without formatting")
            return nil
        }
        return source
    }()

    init(quiet: TimeInterval, cap: TimeInterval) {
        self.settle = ArticleSettle(
            quiet: quiet,
            cap: cap,
            interstitialGrace: WebArticleService.interstitialGrace
        )
        let config = WKWebViewConfiguration()
        // A fresh jar per pass — no state carried from one import to the
        // next, and no cookie jar the reader did not ask for.
        config.websiteDataStore = .nonPersistent()
        let controller = config.userContentController
        if let readability = Self.readabilitySource {
            controller.addUserScript(WKUserScript(
                source: readability,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }
        if let walker = Self.markdownWalkerSource {
            controller.addUserScript(WKUserScript(
                source: walker,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        super.init()
        webView.navigationDelegate = self
    }

    // MARK: Extraction driver

    /// Runs `load`, waits until the page may be read, extracts, and always
    /// tears the pass down. `sourceURL` is the article's real URL
    /// (loadHTMLString leaves webView.url at about:blank).
    func extract(load: (WKWebView) -> Void, route: WebArticle.Route, sourceURL: URL?) async -> WebArticle? {
        if await runUntilSettled(load: load, route: route) == .interstitial {
            // A bot check that did not clear. It is a short page of
            // challenge copy, and the scorer would otherwise hand it back
            // as the article ("Just a moment…", 189 characters).
            Log.shared.info("WebArticle: \(route.rawValue) pass stopped at a bot-check page — \(sourceURL?.absoluteString ?? "")")
            await MainActor.run { self.tearDown() }
            return nil
        }

        let article = await readabilityExtract(route: route, sourceURL: sourceURL)
        await MainActor.run { self.tearDown() }
        return article
    }

    /// The batch conversion: many documents, ONE webview, ONE JS call.
    ///
    /// A feed's entry bodies and the pages fetched for their full text do
    /// not need a navigation each — the HTML is already here, and
    /// `DOMParser` turns it into a document in memory. One call for the
    /// whole feed is what keeps a 100-entry feed an import of seconds
    /// rather than minutes.
    func convert(documents: [ConversionDocument]) async -> [String] {
        // The outcome does not matter here: the batch conversion needs the
        // WAIT (a document in view to convert into), not the verdict.
        _ = await runUntilSettled(load: { webview in
            webview.loadHTMLString(
                "<html><head><meta charset=\"utf-8\"></head><body></body></html>",
                baseURL: documents.first?.base
            )
        }, route: nil)
        let markdowns = await convertExtract(documents: documents)
        await MainActor.run { self.tearDown() }
        return markdowns
    }

    @MainActor private func tearDown() {
        webView.configuration.userContentController.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    /// Loads the page and polls until `settle` says it may be read. Runs
    /// on main: the webview, its delegate callbacks and the probe all do.
    @MainActor private func runUntilSettled(load: (WKWebView) -> Void, route: WebArticle.Route?) async -> ArticleSettle.Outcome {
        load(webView)
        settle.start(at: Self.now)

        while true {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return .capped }
            // A document has to be in view before the page can be asked.
            if settle.hasCommittedDocument {
                settle.probe(await probeDocument(route: route), at: Self.now)
            }
            if let outcome = settle.outcome(at: Self.now) { return outcome }
        }
    }

    // MARK: Readiness

    /// The page probe. It only REPORTS; what the answers mean is
    /// `ArticleSettle`'s and `InterstitialPage`'s (both in the package).
    ///
    /// The marker lives on the window of this document alone, so a
    /// navigation — a bot check clearing, a redirect — reads as a new
    /// document. A SHORT page's own text is reported because that is what
    /// a bot-check page is recognised by; a long page's text is never read
    /// here (it cannot be one), and script and style text never counts.
    private static let readinessProbe = """
    (function () {
      try {
        var d = document;
        var id = window.__snPassDoc;
        if (!id) {
          id = String(Date.now()) + '-' + String(Math.random());
          window.__snPassDoc = id;
        }
        var text = '';
        if (d.body && d.body.getElementsByTagName('*').length < 600) {
          var walker = d.createTreeWalker(d.body, NodeFilter.SHOW_TEXT);
          var parts = [], node;
          while ((node = walker.nextNode())) {
            var owner = node.parentNode;
            var name = owner ? String(owner.nodeName).toUpperCase() : '';
            if (name === 'SCRIPT' || name === 'STYLE' || name === 'NOSCRIPT') { continue; }
            var value = String(node.nodeValue || '');
            if (!value.trim()) { continue; }
            parts.push(value);
          }
          text = parts.join(' ').slice(0, 1501);
        }
        var root = false;
        try { root = !!d.querySelector('article, main, [role="main"]'); } catch (e) {}
        return JSON.stringify({
          id: id,
          ready: d.readyState === 'interactive' || d.readyState === 'complete',
          title: String(d.title || '').slice(0, 120),
          href: String((d.location && d.location.href) || '').slice(0, 300),
          text: text,
          root: root
        });
      } catch (e) {
        return JSON.stringify({ id: '', ready: false, title: '', href: '', text: '', root: false });
      }
    })()
    """

    private struct DocumentProbe: Decodable {
        let id: String
        let ready: Bool
        let title: String
        let href: String
        let text: String
        let root: Bool
    }

    /// What the page says about the document in view — nil when the probe
    /// itself failed or hit its bound.
    ///
    /// `route` is nil for the batch conversion (a document we wrote
    /// ourselves) and `.rendered` for a real navigation. A navigation
    /// begins on the web view's OWN empty document: that document answers
    /// "parsed" and would let the pass read a blank page as if it were the
    /// article, so it is not an answer about the page that was asked for.
    @MainActor private func probeDocument(route: WebArticle.Route?) async -> ArticleSettle.Probe? {
        guard case .value(let raw, nil) = await evaluate(Self.readinessProbe, bound: WebArticleService.probeTimeout),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let probe = try? JSONDecoder().decode(DocumentProbe.self, from: data),
              !probe.id.isEmpty else { return nil }
        if route == .rendered && probe.href.isBlankDocument { return nil }
        return ArticleSettle.Probe(
            document: probe.id,
            parsed: probe.ready,
            interstitial: InterstitialPage.isBotCheck(
                title: probe.title,
                sample: probe.text,
                hasArticleRoot: probe.root
            )
        )
    }

    /// One JS call that cannot hang the pipeline.
    ///
    /// The race: JS answer vs. the hard bound — and the bound MUST win even
    /// when the answer never comes. A task-group race would drain the group
    /// on exit, i.e. wait for the hung JS task itself, so this uses the
    /// completion-callback form of evaluateJavaScript with a claim-guarded
    /// continuation: WebKit's completion and the detached timeout both try
    /// to resume, exactly one of them wins. The late completion of a
    /// suspended webview is dropped harmlessly — the teardown deallocates
    /// the webview either way.
    @MainActor private func evaluate(_ script: String, bound: TimeInterval) async -> EvalOutcome {
        await withCheckedContinuation { continuation in
            let claim = OnceClaim()
            self.webView.evaluateJavaScript(script) { result, error in
                guard claim.claim() else { return }
                continuation.resume(returning: .value(result, error))
            }
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(bound * 1_000_000_000))
                guard claim.claim() else { return }
                continuation.resume(returning: .timedOut)
            }
        }
    }

    // MARK: Readability

    /// The in-page extraction: clone the DOM, run Readability, and post the
    /// JSON back in one string — evaluateJavaScript's bridging chokes on
    /// nothing that way.
    @MainActor private func readabilityExtract(route: WebArticle.Route, sourceURL: URL?) async -> WebArticle? {
        guard Self.readabilitySource != nil else { return nil }
        // The reader-mode plan: the chrome to strip, the article roots to
        // try, and the threshold a root must clear. The lists come from
        // the package (SpeechLogic's ReaderModeExtraction), so the script
        // and the plan cannot drift.
        let planJSON = ReaderModeExtraction.selectorsJSON
        let js = """
        (function () {
          if (typeof Readability === 'undefined')
            return JSON.stringify({ ok: false, error: 'readability-missing' });
          try {
            var PLAN = \(planJSON);

            // The chrome comes off the CLONE before anything is scored:
            // a sticky header, a "related articles" rail or a footer full
            // of links must not be able to out-score the story.
            function stripChrome(root) {
              var selectors = PLAN.stripSelectors || [];
              for (var i = 0; i < selectors.length; i++) {
                var nodes = root.querySelectorAll(selectors[i]);
                for (var j = nodes.length - 1; j >= 0; j--) {
                  var node = nodes[j];
                  if (node && node.parentNode) { node.parentNode.removeChild(node); }
                }
              }
            }

            function textOf(root) {
              if (!root) { return ''; }
              return (root.innerText || root.textContent || '').trim();
            }

            function metaValue(name) {
              var el = document.querySelector('meta[name="' + name + '"]')
                || document.querySelector('meta[property="' + name + '"]');
              return el && el.getAttribute('content') ? el.getAttribute('content') : '';
            }

            function toMarkdown(root, title) {
              var markdown = '';
              try {
                if (typeof __snArticleToMarkdown === 'function' && root) {
                  markdown = __snArticleToMarkdown(root, document.baseURI, title || '') || '';
                }
              } catch (e) {
                markdown = '';
              }
              return markdown;
            }

            // --- 1. The ARTICLE FAST PATH ---------------------------------
            // A page that carries a real <article> (or <main>) already
            // says where its article is: the scoring can be skipped. The
            // root must carry real text — a stub <article> (a "related
            // posts" box, an empty app shell) must not win over the story.
            //
            // The fast path returns the article as MARKDOWN only: the
            // DOM's textContent runs the paragraphs together ("onetwo"),
            // while the markdown walker keeps the block structure. The
            // plain text is derived from that markdown on the native side
            // (the same MarkdownText machinery the notes use).
            var roots = PLAN.articleRootSelectors || [];
            for (var r = 0; r < roots.length; r++) {
              var candidate = null;
              try { candidate = document.querySelector(roots[r]); } catch (e) { candidate = null; }
              if (!candidate) { continue; }
              if (textOf(candidate).length < PLAN.minArticleChars) { continue; }
              // The title first: the walker drops a leading heading equal
              // to it, so the note does not print its own headline twice.
              var fastTitle = metaValue('og:title') || document.title || '';
              var fastClone = candidate.cloneNode(true);
              stripChrome(fastClone);
              var fastMarkdown = toMarkdown(fastClone, fastTitle);
              if (fastMarkdown.length < PLAN.minArticleChars) { continue; }
              return JSON.stringify({
                ok: true,
                title: fastTitle,
                byline: metaValue('author'),
                siteName: metaValue('og:site_name'),
                excerpt: fastMarkdown.slice(0, 100),
                text: '',
                markdown: fastMarkdown,
                textFromMarkdown: true
              });
            }

            // --- 2. The scored path --------------------------------------
            var clone = document.cloneNode(true);
            stripChrome(clone);
            var parsed = new Readability(clone, { charThreshold: 80 }).parse();
            if (!parsed || !parsed.textContent || parsed.textContent.trim().length < 1)
              return JSON.stringify({ ok: false, error: 'unreadable' });
            // Content DOM → GFM markdown (html-to-markdown.js). Guarded so a
            // walker bug can only cost the formatting, never the article:
            // the payload still carries textContent as the fallback.
            //
            // Readability's default serializer returns `content` as an HTML
            // STRING (`el.innerHTML` — the @mozilla/readability contract on
            // every 0.3+ release, confirmed in our vendored 0.5.0). Handing
            // that string to the walker yields nothing (no childNodes), which
            // is why every article once imported flat. Re-parse it into a DOM
            // first; a future version returning a real node skips the parse.
            var markdown = '';
            try {
              if (typeof __snArticleToMarkdown === 'function' && parsed.content) {
                var contentRoot = parsed.content;
                if (typeof contentRoot === 'string') {
                  contentRoot = new DOMParser().parseFromString(contentRoot, 'text/html');
                }
                contentRoot = contentRoot.documentElement
                  || contentRoot.body
                  || contentRoot;
                markdown = __snArticleToMarkdown(contentRoot, document.baseURI, parsed.title || '') || '';
              }
            } catch (e) {
              markdown = '';
            }
            return JSON.stringify({
              ok: true,
              title: parsed.title || '',
              byline: parsed.byline || '',
              siteName: parsed.siteName || '',
              excerpt: parsed.excerpt || '',
              text: parsed.textContent || '',
              markdown: markdown
            });
          } catch (e) {
            return JSON.stringify({ ok: false, error: String(e) });
          }
        })()
        """
        let outcome = await evaluate(js, bound: WebArticleService.extractionTimeout)
        guard case .value(let raw, let error) = outcome else {
            Log.shared.info("WebArticle: extraction JS hit the \(Int(WebArticleService.extractionTimeout))s bound — \(route.rawValue) pass")
            return nil
        }
        guard error == nil, let html = raw as? String,
              let data = html.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ExtractedArticle.self, from: data) else {
            Log.shared.info("WebArticle: extraction call failed on \(route.rawValue) pass\(error.map { ": \($0.localizedDescription)" } ?? "")")
            return nil
        }
        guard decoded.ok else {
            Log.shared.info("WebArticle: \(route.rawValue) extraction: \(decoded.error ?? "empty")")
            return nil
        }
        // The reader-mode FAST PATH hands the article back as markdown
        // only: the DOM's textContent runs the paragraphs together
        // ("onetwo"), while the markdown walker keeps the block
        // structure. The plain text is derived from that markdown — the
        // same MarkdownText machinery the notes use, so an imported
        // article reads exactly like a typed one.
        var rawText = decoded.text ?? ""
        if decoded.textFromMarkdown == true {
            rawText = decoded.markdown.map { MarkdownText.plainText($0) } ?? ""
        }
        guard !rawText.isEmpty else {
            Log.shared.info("WebArticle: \(route.rawValue) extraction: \(decoded.error ?? "empty")")
            return nil
        }
        let text = Self.postprocess(rawText)
        guard text.count >= 40 else {
            Log.shared.info("WebArticle: \(route.rawValue) pass produced only \(text.count) chars — treating as nothing")
            return nil
        }
        // The markdown is kept only when it plausibly covers the same
        // article: the walker flattens links/images into syntax but drops
        // nothing else, so a result far shorter than the text means the
        // conversion went sideways — fall back to plain text wholesale
        // rather than ship a truncated article.
        var markdown: String?
        if let rawMarkdown = decoded.markdown {
            let cleaned = Self.postprocessMarkdown(rawMarkdown)
            if !cleaned.isEmpty, cleaned.count >= max(40, text.count / 3) {
                markdown = cleaned
            } else {
                Log.shared.info("WebArticle: \(route.rawValue) markdown unusable (\(cleaned.count) chars vs \(text.count) text) — importing plain")
            }
        }
        return WebArticle(
            title: decoded.title ?? "",
            byline: (decoded.byline?.isEmpty ?? true) ? nil : decoded.byline,
            siteName: (decoded.siteName?.isEmpty ?? true) ? nil : decoded.siteName,
            excerpt: (decoded.excerpt?.isEmpty ?? true) ? nil : decoded.excerpt,
            text: text,
            markdown: markdown,
            sourceURL: sourceURL ?? webView.url ?? URL(string: "about:blank")!,
            route: route
        )
    }

    // MARK: Batch conversion

    /// Many documents → many markdown strings, in ONE JS call.
    ///
    /// A feed's entry body is HTML that never needed a navigation, and the
    /// page fetched for a teaser is HTML the reader already has. Both are
    /// turned into documents in memory (`DOMParser`) and walked by the
    /// same `html-to-markdown.js` the article path uses; a page fetched for
    /// its FULL text goes through Readability first.
    @MainActor private func convertExtract(documents: [ConversionDocument]) async -> [String] {
        guard Self.markdownWalkerSource != nil else {
            return Array(repeating: "", count: documents.count)
        }
        let payload: [[String: String]] = documents.map { document in
            [
                "kind": document.kind.rawValue,
                "html": document.html,
                "base": document.base.absoluteString,
                "title": document.title,
            ]
        }
        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return Array(repeating: "", count: documents.count)
        }
        let js = """
        (function () {
          try {
            var DOCS = \(json);
            var out = [];
            for (var i = 0; i < DOCS.length; i++) {
              var spec = DOCS[i];
              var markdown = '';
              try {
                var parsedDoc = new DOMParser().parseFromString(spec.html, 'text/html');
                // The document's own base: relative links and images must
                // resolve against the page they came from, not against the
                // blank page this call runs in.
                try {
                  if (parsedDoc.head) {
                    var baseEl = parsedDoc.createElement('base');
                    baseEl.setAttribute('href', spec.base || '');
                    parsedDoc.head.insertBefore(baseEl, parsedDoc.head.firstChild);
                  }
                } catch (e) { }
                if (spec.kind === 'page' && typeof Readability !== 'undefined') {
                  var article = new Readability(parsedDoc, { charThreshold: 80 }).parse();
                  if (article && article.content) {
                    var contentRoot = article.content;
                    if (typeof contentRoot === 'string') {
                      contentRoot = new DOMParser().parseFromString(contentRoot, 'text/html');
                    }
                    contentRoot = contentRoot.documentElement || contentRoot.body || contentRoot;
                    if (typeof __snArticleToMarkdown === 'function') {
                      markdown = __snArticleToMarkdown(contentRoot, spec.base || '', article.title || '') || '';
                    }
                  }
                }
                if (!markdown) {
                  // The body as it stands — the fallback when a page could
                  // not be read as an article.
                  var root = parsedDoc.body || parsedDoc.documentElement;
                  if (root && typeof __snArticleToMarkdown === 'function') {
                    markdown = __snArticleToMarkdown(root, spec.base || '', spec.title || '') || '';
                  }
                }
              } catch (e) {
                markdown = '';
              }
              out.push(markdown);
            }
            return JSON.stringify(out);
          } catch (e) {
            return JSON.stringify([]);
          }
        })()
        """
        let outcome = await evaluate(js, bound: WebArticleService.extractionTimeout)
        guard case .value(let raw, let error) = outcome else {
            Log.shared.info("WebArticle: batch conversion hit the \(Int(WebArticleService.extractionTimeout))s bound")
            return Array(repeating: "", count: documents.count)
        }
        guard error == nil, let text = raw as? String,
              let data = text.data(using: .utf8),
              let markdowns = try? JSONDecoder().decode([String].self, from: data) else {
            Log.shared.info("WebArticle: batch conversion failed\(error.map { ": \($0.localizedDescription)" } ?? "")")
            return Array(repeating: "", count: documents.count)
        }
        return markdowns
    }

    private struct ExtractedArticle: Codable {
        let ok: Bool
        var title: String?
        var byline: String?
        var siteName: String?
        var excerpt: String?
        var text: String?
        var markdown: String?
        /// The article came back as MARKDOWN only (the reader-mode fast
        /// path): the plain text is derived from the markdown on this
        /// side, because the DOM's textContent runs the paragraphs
        /// together.
        var textFromMarkdown: Bool?
        var error: String?
    }

    /// Readability's textContent joins blocks with newlines; collapse the
    /// runs, drop blank-edge lines, cap the note-sized length.
    private static func postprocess(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        let lines = collapsed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return String(lines.joined(separator: "\n\n").prefix(WebArticleService.maxTextChars))
    }

    /// Markdown keeps its structure: same blank-run collapse and length cap
    /// as `postprocess`, but no per-line whitespace stripping — code fences
    /// and nested lists are whitespace-significant.
    private static func postprocessMarkdown(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return String(
            collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(WebArticleService.maxTextChars)
        )
    }

    // MARK: WKNavigationDelegate (main thread, per WebKit)

    // Main-frame navigations only (WebKit sends these for no other frame),
    // so an ad's iframe cannot look like the page going somewhere else.

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        settle.navigate(.started, at: Self.now)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        settle.navigate(.committed, at: Self.now)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        settle.navigate(.finished, at: Self.now)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        settle.navigate(.failed, at: Self.now)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        settle.navigate(.failed, at: Self.now)
    }
}
