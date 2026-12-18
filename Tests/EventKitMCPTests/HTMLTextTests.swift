import XCTest
@testable import EventKitMCPCore

final class HTMLTextTests: XCTestCase {
    // Shaped like a Google Calendar invite's description (invented content).
    let googleStyle = """
        <p><span><span>Hi all,</span></span></p><p>Quarterly planning &amp; budget review.<br>Bring your \
        numbers.</p><p>Join: <a href="https://meet.example.com/abc-defg-hij">https://meet.example.com/abc-defg-hij</a><br>\
        Dial-in: <a href="tel:+15550100">+1 555-0100</a>&nbsp;&nbsp;PIN: 1234</p><ul><li>Revenue</li><li>Hiring&#8212;Q1</li></ul>
        """

    func testGoogleStyleInviteBecomesReadableText() {
        let text = HTMLText.plain(googleStyle)
        XCTAssertEqual(text, """
            Hi all,

            Quarterly planning & budget review.
            Bring your numbers.

            Join: https://meet.example.com/abc-defg-hij
            Dial-in: +1 555-0100 (tel:+15550100) PIN: 1234

            - Revenue
            - Hiring—Q1
            """)
    }

    func testPlainNotesAreLeftExactlyAsTheyAre() {
        // "<" and "&" in ordinary notes are not HTML, and must survive untouched.
        for plain in ["Bring 2 < 3 chairs & snacks", "a &amp; b is fine here", "Line 1\n\n\n\nLine 2", "<not a tag> ok"] {
            XCTAssertEqual(HTMLText.plain(plain), plain)
        }
    }

    func testEscapedMarkupStaysLiteral() {
        // &lt;b&gt; is text that *shows* a tag; it must not turn into one, or vanish.
        XCTAssertEqual(HTMLText.plain("<p>Use &lt;b&gt; for bold</p>"), "Use <b> for bold")
    }

    func testEntities() {
        XCTAssertEqual(HTMLText.decodeEntities("&amp;&lt;&gt;&quot;&#39;&#x41;&#66;&hellip;&unknown;"), "&<>\"'AB…&unknown;")
    }

    func testScriptAndStyleContentIsDropped() {
        XCTAssertEqual(HTMLText.plain("<div>Hi<style>p{color:red}</style><script>\nalert(1)\n</script></div>"), "Hi")
    }

    func testBlankLinesCollapse() {
        XCTAssertEqual(HTMLText.plain("<p>One</p><p></p><p></p><br><br><p>Two</p>"), "One\n\nTwo")
    }
}
