import XCTest
@testable import SpeechLogic

/// ArticleSettle: when the importer's offscreen web view is allowed to read
/// the page. The numbers in these tests are the measured ones where there
/// is a measurement (a news page that never finishes loading, a first byte
/// that takes 6 s and 13 s to arrive) and the rule's own parameters where
/// there is not.
final class ArticleSettleTests: XCTestCase {

    private func settle(quiet: TimeInterval = 1.5, cap: TimeInterval = 10, grace: TimeInterval = 6) -> ArticleSettle {
        ArticleSettle(quiet: quiet, cap: cap, interstitialGrace: grace)
    }

    private func page(_ id: String = "doc", parsed: Bool = true, interstitial: Bool = false) -> ArticleSettle.Probe {
        ArticleSettle.Probe(document: id, parsed: parsed, interstitial: interstitial)
    }

    // MARK: - The direct pass: HTML the importer already holds

    func testAPageIsReadyOneQuietAfterItWasParsed() {
        var state = settle()
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.05)
        state.navigate(.finished, at: 0.3)
        state.probe(page(parsed: false), at: 0.3)
        XCTAssertNil(state.outcome(at: 1), "still being parsed: there is no complete article in it yet")
        state.probe(page(), at: 0.6)
        XCTAssertNil(state.outcome(at: 2), "parsed at 0.6 — the quiet window is not over")
        XCTAssertEqual(state.outcome(at: 2.1), .ready)
    }

    func testAPageThatNeverFinishesLoadingIsReadOnceParsed() {
        // The measured shape of a news page (bbc.co.uk, techcrunch.com,
        // wordpress.org): the load event waits for ads that never stop
        // arriving, and the whole article is in the DOM long before.
        var state = settle()
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.1)
        state.probe(page(), at: 0.4)
        XCTAssertNil(state.outcome(at: 1))
        XCTAssertEqual(state.outcome(at: 1.9), .ready)
    }

    // MARK: - The rendered pass: a real navigation

    func testASlowFirstByteIsWaitedForAndNotReadAsNothing() {
        // wired.com: an empty body 6 s after the navigation began, then the
        // whole article. The old rule read the view at 3 s.
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        XCTAssertNil(state.outcome(at: 3), "3 s after the navigation began is where the old rule read an empty view")
        XCTAssertNil(state.outcome(at: 5.9))
        state.navigate(.committed, at: 6)
        state.probe(page(parsed: false), at: 6.1)
        XCTAssertNil(state.outcome(at: 6.1), "committed, but the document is still arriving")
        state.probe(page(), at: 6.4)
        XCTAssertEqual(state.outcome(at: 7.9), .ready)
    }

    func testTheFirstResponseGetsNoLongerThanTheCap() {
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        XCTAssertNil(state.outcome(at: 19.9))
        XCTAssertEqual(state.outcome(at: 20), .capped)
    }

    func testAFailedFirstLoadIsGivenUpAfterTheShortWait() {
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.failed, at: 0.4)
        XCTAssertNil(state.outcome(at: 3))
        XCTAssertEqual(state.outcome(at: 3.5), .capped)
    }

    func testAFailedFirstLoadDoesNotEndTheLoadThatStartsAfterIt() {
        // A redirect during the provisional load is reported as a failure
        // of the first load, then the second one begins.
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.failed, at: 0.4)
        state.navigate(.started, at: 0.5)
        XCTAssertNil(state.outcome(at: 3.5))
        XCTAssertNil(state.outcome(at: 10))
        state.navigate(.committed, at: 11)
        state.probe(page(), at: 11.2)
        XCTAssertEqual(state.outcome(at: 12.7), .ready)
    }

    func testALaterNavigationIsWaitedFor() {
        // A page whose own script sends the reader on: the document in
        // view is about to be replaced, so it is not read.
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.2)
        state.probe(page("first"), at: 0.4)
        XCTAssertNil(state.outcome(at: 0.6))
        state.navigate(.started, at: 0.8)
        state.probe(page("first"), at: 1)
        XCTAssertNil(state.outcome(at: 3), "the first document is parsed and quiet, but a new one is on its way")
        state.navigate(.committed, at: 3.5)
        state.probe(page("second", parsed: false), at: 3.6)
        XCTAssertNil(state.outcome(at: 3.6))
        state.probe(page("second"), at: 4)
        XCTAssertNil(state.outcome(at: 5.4))
        XCTAssertEqual(state.outcome(at: 5.5), .ready)
    }

    func testANewDocumentKeepsTheOldOnesParseTimeOutOfIt() {
        // The old document was parsed at 0.4; the new one only at 4 — its
        // quiet window cannot start at the old one's time.
        var state = settle()
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.1)
        state.probe(page("first"), at: 0.4)
        state.navigate(.started, at: 0.5)
        state.navigate(.committed, at: 3.9)
        state.probe(page("second"), at: 4)
        XCTAssertNil(state.outcome(at: 5.4))
        XCTAssertEqual(state.outcome(at: 5.5), .ready)
    }

    // MARK: - Bot-check pages

    func testABotCheckThatClearsIsWaitedThrough() {
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.5)
        state.probe(page("check", interstitial: true), at: 0.8)
        XCTAssertNil(state.outcome(at: 3), "a check page is parsed and quiet, and is still not the article")
        state.navigate(.started, at: 5)
        state.navigate(.committed, at: 5.4)
        state.probe(page("article"), at: 5.6)
        XCTAssertNil(state.outcome(at: 7))
        XCTAssertEqual(state.outcome(at: 7.1), .ready)
    }

    func testABotCheckThatDoesNotClearIsGivenUpBeforeTheCap() {
        var state = settle(cap: 20)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.5)
        state.probe(page("block", interstitial: true), at: 1)
        XCTAssertNil(state.outcome(at: 6.9))
        XCTAssertEqual(state.outcome(at: 7), .interstitial)
    }

    func testABotCheckStillInViewAtTheCapIsNotRead() {
        var state = settle(cap: 10, grace: 30)
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.5)
        state.probe(page("check", interstitial: true), at: 0.8)
        XCTAssertEqual(state.outcome(at: 10), .interstitial)
    }

    // MARK: - Without an answer from the page

    func testWithoutAnAnswerTheLoadEventDecides() {
        var state = settle()
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.1)
        state.navigate(.finished, at: 0.3)
        state.probe(nil, at: 0.6)
        XCTAssertNil(state.outcome(at: 1.7))
        XCTAssertEqual(state.outcome(at: 1.8), .ready)
    }

    func testNothingIsReadyBeforeTheLoadIsAskedFor() {
        var state = settle()
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.1)
        state.probe(page(), at: 0.4)
        XCTAssertNil(state.outcome(at: 100))
    }

    // MARK: - The web view's own first document

    func testWhatHappenedBeforeTheLoadIsIgnored() {
        // A fresh web view can report a document of its own before the
        // load the importer asked for. That document is not the article.
        var state = settle()
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.1)
        state.navigate(.finished, at: 0.2)
        XCTAssertFalse(state.hasCommittedDocument, "a document committed before the load was asked for is not the page")
        state.start(at: 1)
        XCTAssertFalse(state.hasCommittedDocument)
        XCTAssertNil(state.outcome(at: 2.5), "the old document's load event must not make the page ready")
    }

    func testStartClearsTheOldDocumentsParseTime() {
        var state = settle()
        state.start(at: 0)
        state.navigate(.started, at: 0)
        state.navigate(.committed, at: 0.1)
        state.probe(page("first"), at: 0.2)
        XCTAssertNil(state.outcome(at: 1.5))
        // The pass asks for the page again (a second attempt): everything
        // known about the first document is void.
        state.start(at: 2)
        XCTAssertFalse(state.hasCommittedDocument)
        XCTAssertNil(state.outcome(at: 3.4), "the first document's parse time must not carry over")
        state.navigate(.started, at: 2)
        state.navigate(.committed, at: 2.1)
        state.probe(page("second"), at: 2.2)
        XCTAssertEqual(state.outcome(at: 3.7), .ready)
    }
}
