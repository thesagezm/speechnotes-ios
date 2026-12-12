//
//  ArticleSettle.swift
//  SpeechLogic
//
//  WHEN a headless web view's page is ready to be read — and whether what
//  is in view is a page at all.
//
//  Why this exists. The importer reads a page from an offscreen WKWebView.
//  "Ready" used to be decided by clocks alone: 1.5 s after the load event,
//  or 3 s after the navigation began when no load had finished yet, or the
//  10 s cap — whichever came first. On a real navigation that 3 s rule
//  fired while the document was still on its way. Measured in a desktop
//  browser on a fast line (2026-12-12): the body of wired.com and
//  quantamagazine.org stayed EMPTY for 6 s and 13 s after the navigation
//  began, then the whole article appeared at once. Reading at 3 s gave
//  nothing there, and on a slow connection it gives the first part of a
//  half-received document — a truncated import. A bot-check page read the
//  same way ("Just a moment…", 189 characters) was imported as if it were
//  the article.
//
//  So readiness is what the PAGE reports, not what a clock says: a
//  document has committed, it is PARSED (`readyState` is `interactive` or
//  `complete`), and it has then had `quiet` seconds for its own scripts.
//  The clocks stay only as what a page cannot report about itself: the
//  first response, which is on its way until the cap, a load that FAILED
//  (nothing more will come), and a page that never stops.
//
//  Pure decisions by design — it lives in the SpeechLogic package, so the
//  logic-tests job in CI exercises it on every push. WebArticleService's
//  pass only forwards WebKit's navigation events and the page probe's
//  answers, each with a timestamp.
//

import Foundation

/// Decides when an offscreen web view has the page it was asked for.
///
/// Feed it events as they happen — `start`, `navigate`, `probe` — each with
/// the time it happened, then ask `outcome(at:)`. `nil` means keep waiting.
public struct ArticleSettle {

    /// A WKNavigationDelegate callback, by what it says about the page.
    public enum Navigation {
        /// `didStartProvisionalNavigation` — a document is on its way.
        case started
        /// `didCommit` — a document is in view (the one that will be read).
        case committed
        /// `didFinish` — the load event.
        case finished
        /// `didFail` / `didFailProvisionalNavigation`.
        case failed
    }

    /// The page probe's answer about the document in view.
    public struct Probe: Equatable {
        /// Identifies the document: a marker on its own window, so a
        /// navigation (a bot check that clears, a redirect) reads as a
        /// different document.
        public let document: String
        /// `readyState` is `interactive` or `complete`: the whole document
        /// is received and parsed.
        public let parsed: Bool
        /// The page in view is a bot check / block page, not an article.
        public let interstitial: Bool

        public init(document: String, parsed: Bool, interstitial: Bool) {
            self.document = document
            self.parsed = parsed
            self.interstitial = interstitial
        }
    }

    public enum Outcome: Equatable {
        /// Parsed, and quiet for `quiet` seconds since.
        case ready
        /// The cap ran out (or the first response never came): read
        /// whatever is in view, as the pass always did at its limit.
        case capped
        /// A bot-check page that did not clear. Nothing to import.
        case interstitial
    }

    /// Seconds of silence after the document is parsed, for the page's own
    /// scripts to put their content in.
    public let quiet: TimeInterval
    /// Hard stop, seconds after `start(at:)`.
    public let cap: TimeInterval
    /// How long a bot-check page is given to clear before it is taken for
    /// a block page. A check that passes usually does so in a few seconds
    /// and then navigates; a block page never moves.
    public let interstitialGrace: TimeInterval

    private var started = false
    private var startedAt: TimeInterval = 0
    private var lastActivity: TimeInterval = 0
    /// A navigation has begun and not yet committed or failed.
    private var navigationInFlight = false
    private var everCommitted = false
    private var didFinish = false

    private var visibleDocument: String?
    private var parsedAt: TimeInterval?
    private var interstitialSince: TimeInterval?
    /// The last answer about the document in view; nil when the last probe
    /// failed.
    private var lastProbe: Probe?

    public init(quiet: TimeInterval, cap: TimeInterval, interstitialGrace: TimeInterval = 6) {
        self.quiet = quiet
        self.cap = cap
        self.interstitialGrace = interstitialGrace
    }

    /// The load has been asked for.
    ///
    /// The state is cleared HERE, not in `init`: a web view's own first
    /// document can report a navigation of its own, and that document is
    /// not the one the reader asked for. Everything known before this
    /// moment is void.
    public mutating func start(at now: TimeInterval) {
        started = true
        startedAt = now
        lastActivity = now
        navigationInFlight = false
        everCommitted = false
        didFinish = false
        visibleDocument = nil
        parsedAt = nil
        interstitialSince = nil
        lastProbe = nil
    }

    /// Whether any document has committed — the earliest the page can be
    /// asked about itself.
    public var hasCommittedDocument: Bool { everCommitted }

    public mutating func navigate(_ event: Navigation, at now: TimeInterval) {
        // Before the load was asked for, whatever happened in the web view
        // is not about this page.
        guard started else { return }
        lastActivity = now
        switch event {
        case .started:
            navigationInFlight = true
        case .committed:
            navigationInFlight = false
            everCommitted = true
        case .finished:
            navigationInFlight = false
            didFinish = true
        case .failed:
            navigationInFlight = false
        }
    }

    /// The page probe's answer — nil when the probe itself failed.
    public mutating func probe(_ probe: Probe?, at now: TimeInterval) {
        guard let probe else {
            lastProbe = nil
            return
        }
        if probe.document != visibleDocument {
            // A new document: everything known about the old one is void.
            visibleDocument = probe.document
            parsedAt = nil
            interstitialSince = nil
        }
        if probe.interstitial {
            if interstitialSince == nil { interstitialSince = now }
        } else {
            interstitialSince = nil
        }
        if probe.parsed, parsedAt == nil { parsedAt = now }
        lastProbe = probe
    }

    public func outcome(at now: TimeInterval) -> Outcome? {
        guard started else { return nil }

        // A bot-check page that has stood still this long is a block page.
        if let since = interstitialSince, now - since >= interstitialGrace {
            return .interstitial
        }
        // The cap. A bot-check page in view at the cap is not read either.
        guard now - startedAt < cap else {
            return interstitialSince == nil ? .capped : .interstitial
        }
        // Nothing has committed yet — the FIRST response.
        guard everCommitted else {
            // On its way. The old rule read the page `quiet * 2` seconds
            // after the navigation began, which is why a slow first byte
            // came back as nothing. It gets the cap now.
            guard !navigationInFlight else { return nil }
            // It failed: nothing more will come. The wait is the old short
            // one and not zero, because a load cancelled by a NEWER load
            // (a redirect during the provisional load) is reported as a
            // failure too, and the newer load bumps `lastActivity`.
            return now - lastActivity > quiet * 2 ? .capped : nil
        }
        // A LATER navigation is on its way (a redirect, a check clearing):
        // the document in view is about to be replaced. Wait for it,
        // within the cap.
        guard !navigationInFlight else { return nil }

        guard let probe = lastProbe else {
            // No answer from the page — the navigation events are all
            // there is: quiet after a finished load.
            return didFinish && now - lastActivity >= quiet ? .ready : nil
        }
        // A bot check that is still moving is given its grace.
        guard !probe.interstitial, probe.parsed, let parsedAt else { return nil }
        return now - parsedAt >= quiet ? .ready : nil
    }
}

/// Recognises the interstitial a protected site shows instead of the page:
/// a bot check ("Just a moment…"), a block ("Attention Required! |
/// Cloudflare"), a browser check. It is short, it has no article, and its
/// own words give it away.
///
/// Precision is the point: a real article is never short AND rootless AND
/// worded like a challenge. The phrases below are the ones two real pages
/// used (the Cloudflare block medium.com served, the check stackoverflow.com
/// served) and their close kin; "403", "captcha" and "access denied" in
/// body text are NOT here, because short documentation pages about HTTP
/// status codes are real pages.
public enum InterstitialPage {

    /// A page whose own text runs longer than this is an article, whatever
    /// it says about bot checks.
    public static let maxTextChars = 1_500

    /// A title that BEGINS with one of these (case-insensitive).
    static let titlePrefixes = [
        "just a moment",
        "attention required",
        "access denied",
        "access to this page has been denied",
        "pardon our interruption",
        "security check",
        "one more step",
        "checking your browser",
        "verifying you are human",
        "verify you are human",
        "bot verification",
        "ddos",
        "are you a human",
        "human verification",
        "browser check",
        "before you continue",
    ]

    /// A phrase anywhere in a short page's own text (case-insensitive).
    static let textPhrases = [
        "enable javascript and cookies to continue",
        "_cf_chl_opt",
        "verifying you are human",
        "you are not a bot",
        "verifies you are human",
        "needs to review the security of your connection",
        "checking your browser before accessing",
        "security service to protect itself",
        "cloudflare ray id",
        "you have been blocked",
        "request blocked",
        "complete the security check",
        "unusual activity has been detected",
        "detected unusual activity",
        "are you a robot",
        "prove you are human",
        "prove that you are human",
        "human verification",
        "bot verification",
        "ddos protection",
        "access to this page has been denied",
    ]

    /// - Parameters:
    ///   - title: the document's title.
    ///   - sample: the page's own text (no script or style). A sample cut
    ///     at `maxTextChars + 1` characters says "longer than the limit".
    ///   - hasArticleRoot: the page has an `<article>`, `<main>` or
    ///     `[role="main"]`.
    public static func isBotCheck(title: String, sample: String, hasArticleRoot: Bool) -> Bool {
        guard sample.count <= maxTextChars, !hasArticleRoot else { return false }
        let loweredTitle = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if titlePrefixes.contains(where: { loweredTitle.hasPrefix($0) }) { return true }
        let loweredText = normalized(sample).lowercased()
        return textPhrases.contains { loweredText.contains($0) }
    }

    /// Whitespace runs collapsed to one space, so a phrase broken across
    /// lines in the page's source still reads as the phrase.
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
