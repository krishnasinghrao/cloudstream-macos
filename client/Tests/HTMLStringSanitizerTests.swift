import XCTest
@testable import CloudStream

/// Single-pass entity decoding (U-62). The old implementation replaced
/// `&#65;` with the literal digits "65".
final class HTMLStringSanitizerTests: XCTestCase {
    func testNumericEntityDecodesToCharacter() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&#65;&#66;&#67;"), "ABC")
    }

    func testHexEntityDecodesToCharacter() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&#x41;&#x42;"), "AB")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&#X26;"), "&")
    }

    func testMultibyteNumericEntity() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&#233;"), "é")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&#20013;"), "中")
    }

    func testNamedEntities() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("Tom &amp; Jerry &lt;3 &quot;hi&quot; &hellip;"), "Tom & Jerry <3 \"hi\" …")
    }

    func testDoubleEncodedEntityDoesNotDoubleDecode() {
        // `&amp;#65;` must render as the literal `&#65;`, not "A".
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&amp;#65;"), "&#65;")
    }

    func testUnknownEntityStaysVerbatim() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("&fakeentity;"), "&fakeentity;")
    }

    func testTagsAreStripped() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("<b>Bold</b> and <i>italic</i>"), "Bold and italic")
    }

    func testScriptAndStyleBlocksAreRemovedWithContents() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("<script>alert('xss');</script><p>Hello</p>"), "Hello")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("<style>body { color: red; }</style><span>World</span>"), "World")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("<SCRIPT type=\"text/javascript\">\nconsole.log(1);\n</SCRIPT>Movie synopsis"), "Movie synopsis")
    }

    func testLineBreaks() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("one<br>two<br/>three<p>four</p>"), "one\ntwo\nthree\n\nfour")
    }

    func testTextMadeToBeSlowIsCleanedAtOnce() {
        // Each of these took minutes, on the main thread.
        let texts = [
            String(repeating: "<", count: 200_000),
            String(repeating: "<script>", count: 20_000),
            String(repeating: "<style", count: 20_000),
            "</script>" + String(repeating: "<style>", count: 2_800) + "</script>",
            "a" + String(repeating: "\u{301}", count: 200_000),
        ]
        for text in texts {
            let began = ContinuousClock.now
            XCTAssertLessThanOrEqual(HTMLStringSanitizer.sanitize(text).unicodeScalars.count, HTMLStringSanitizer.maximumLength)
            XCTAssertLessThan(began.duration(to: .now), .seconds(1), String(text.prefix(12)))
        }
    }

    func testOnlyClosedBlocksAreRemoved() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("a<style>x</style>b<script>y</script>c<style>z"), "abcz")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("<style>one</STYLE>Café<style>two</style>!"), "Café!")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("<script>never closed <b>bold</b>"), "never closed bold")
        XCTAssertEqual(HTMLStringSanitizer.sanitize("if a < b then <i>c</i>"), "if a < b then c")
    }

    func testEmptyInput() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize(nil), "")
        XCTAssertEqual(HTMLStringSanitizer.sanitize(""), "")
    }

    func testExcessBlankLinesCollapse() {
        XCTAssertEqual(HTMLStringSanitizer.sanitize("a\n\n\n\nb"), "a\n\nb")
    }
}
