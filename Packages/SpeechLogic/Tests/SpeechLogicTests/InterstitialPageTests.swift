import XCTest
@testable import SpeechLogic

/// InterstitialPage: the bot-check and block pages a protected site shows
/// instead of the page the reader asked for.
final class InterstitialPageTests: XCTestCase {

    /// The page medium.com served the importer's plain fetch (HTTP 403).
    private static let cloudflareBlockSample = """
    Please enable cookies. Sorry, you have been blocked You are unable to access medium.com Why have I been \
    blocked? This website is using a security service to protect itself from online attacks. The action you \
    just performed triggered the security solution. There are several actions that could trigger this block \
    including submitting a certain word or phrase, a SQL command or malformed data. What can I do to resolve \
    this? You can email the site owner to let them know you were blocked. Please include what you were doing \
    when this page came up and the Cloudflare Ray ID found at the bottom of this page.
    """

    func testTheCloudflareBlockPageIsRecognised() {
        XCTAssertTrue(InterstitialPage.isBotCheck(
            title: "Attention Required! | Cloudflare",
            sample: Self.cloudflareBlockSample,
            hasArticleRoot: false
        ))
    }

    func testTheCloudflareCheckPageIsRecognised() {
        // What stackoverflow.com serves: the title, and the noscript copy.
        XCTAssertTrue(InterstitialPage.isBotCheck(
            title: "Just a moment...",
            sample: "Enable JavaScript and cookies to continue",
            hasArticleRoot: false
        ))
    }

    func testACheckPageIsRecognisedByItsCopyWhenTheTitleSaysNothing() {
        XCTAssertTrue(InterstitialPage.isBotCheck(
            title: "",
            sample: "stackoverflow.com needs to review the security of your connection before proceeding. "
                + "This page is displayed while the website verifies you are not a bot.",
            hasArticleRoot: false
        ))
    }

    func testAPhraseBrokenAcrossLinesStillCounts() {
        XCTAssertTrue(InterstitialPage.isBotCheck(
            title: "",
            sample: "Checking\n   your browser before\n\taccessing example.com. This process is automatic.",
            hasArticleRoot: false
        ))
    }

    func testAShortPageAboutStatusCodesIsNotABlockPage() {
        // The body phrases deliberately leave out "403" and "access denied".
        XCTAssertFalse(InterstitialPage.isBotCheck(
            title: "403 Forbidden",
            sample: "403 Forbidden. The request was valid, but the server refuses to authorize it. "
                + "The owner of the page has removed it or restricted access to it.",
            hasArticleRoot: false
        ))
    }

    func testAShortNoteAboutCaptchasIsNotACheckPage() {
        XCTAssertFalse(InterstitialPage.isBotCheck(
            title: "The captcha is finally dying",
            sample: "The captcha is finally dying. After twenty years of squinting at traffic lights, "
                + "the major browsers are moving on to quieter signals.",
            hasArticleRoot: false
        ))
    }

    func testALongPageIsAnArticleWhateverItQuotes() {
        let quote = "The page said, verbatim, Verifying you are human. This may take a few seconds. "
        XCTAssertTrue(quote.count < InterstitialPage.maxTextChars)
        let article = quote + String(repeating: " And then it went on about the lawsuit. ", count: 60)
        XCTAssertGreaterThan(article.count, InterstitialPage.maxTextChars)
        XCTAssertFalse(InterstitialPage.isBotCheck(title: "Attention required", sample: article, hasArticleRoot: false))
    }

    func testASampleCutAtTheLimitSaysLongerThanTheLimit() {
        let cut = String(repeating: "a", count: InterstitialPage.maxTextChars + 1)
        XCTAssertFalse(InterstitialPage.isBotCheck(title: "Just a moment...", sample: cut, hasArticleRoot: false))
    }

    func testAPageWithAnArticleRootIsNotABlockPage() {
        XCTAssertFalse(InterstitialPage.isBotCheck(
            title: "Access Denied: what it is like to be locked out",
            sample: "It began with an email. Then the screen said Access to this page has been denied.",
            hasArticleRoot: true
        ))
    }

    func testTitlesAreMatchedFromTheirStartOnly() {
        XCTAssertTrue(InterstitialPage.isBotCheck(title: "DDoS-Guard", sample: "", hasArticleRoot: false))
        XCTAssertTrue(InterstitialPage.isBotCheck(title: "  One more step ", sample: "", hasArticleRoot: false))
        XCTAssertFalse(InterstitialPage.isBotCheck(title: "A security check for ageing bridges", sample: "", hasArticleRoot: false))
    }
}
