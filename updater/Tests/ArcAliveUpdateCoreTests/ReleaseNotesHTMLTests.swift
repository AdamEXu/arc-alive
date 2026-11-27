import Foundation
import Testing
@testable import ArcAliveUpdateCore

@Suite struct ReleaseNotesHTMLTests {
    @Test
    func testAllowedFragmentValidates() throws {
        let html = "<h2>Chromium</h2><p>Text with <em>emphasis</em>, <strong>bold</strong> and <code>code</code>.</p><ul><li><a href=\"https://example.com/notes?a=1&amp;b=2\">Details</a></li></ul><ol><li>Second</li></ol>"
        let notes = try ReleaseNotesHTML(validating: html)
        expectEqual(notes.html, html)
    }

    @Test
    func testSizeLimitIsEnforcedInUTF8Bytes() {
        let exactlyAtLimit = String(repeating: "a", count: ReleaseNotesHTML.maximumUTF8ByteCount)
        expectNoThrow(try ReleaseNotesHTML(validating: exactlyAtLimit))

        let overLimit = String(repeating: "a", count: ReleaseNotesHTML.maximumUTF8ByteCount + 1)
        expectThrowsError(try ReleaseNotesHTML(validating: overLimit)) { error in
            expectEqual(
                error as? ReleaseNotesHTMLValidationError,
                .exceedsSizeLimit(byteCount: ReleaseNotesHTML.maximumUTF8ByteCount + 1)
            )
        }

        let multibyteOverLimit = String(repeating: "é", count: ReleaseNotesHTML.maximumUTF8ByteCount / 2 + 1)
        expectThrowsError(try ReleaseNotesHTML(validating: multibyteOverLimit)) { error in
            guard case .exceedsSizeLimit = error as? ReleaseNotesHTMLValidationError else {
                return recordFailure("expected size limit error, got \(error)")
            }
        }
    }

    @Test
    func testCDATAEndSequenceIsRejected() {
        expectThrowsError(try ReleaseNotesHTML(validating: "<p>notes ]]></p>")) { error in
            expectEqual(error as? ReleaseNotesHTMLValidationError, .containsForbiddenSequence)
        }
    }

    @Test
    func testDisallowedElementsAndAttributesAreRejected() {
        let cases: [(String, ReleaseNotesHTMLValidationError)] = [
            ("<script>alert(1)</script>", .disallowedElement("script")),
            ("<p><img src=\"https://example.com/x.png\"></p>", .disallowedElement("img")),
            ("<p><iframe src=\"https://example.com\"></iframe></p>", .disallowedElement("iframe")),
            ("<p><svg><script>alert(1)</script></svg></p>", .disallowedElement("svg")),
            ("<p onclick=\"alert(1)\">x</p>", .disallowedAttribute(element: "p", attribute: "onclick")),
            ("<a href=\"https://example.com\" target=\"_blank\">x</a>", .disallowedAttribute(element: "a", attribute: "target"))
        ]
        for (html, expected) in cases {
            expectThrowsError(try ReleaseNotesHTML(validating: html)) { error in
                expectEqual(error as? ReleaseNotesHTMLValidationError, expected)
            }
        }
    }

    @Test
    func testOnlyHTTPSLinkTargetsAreAccepted() {
        expectThrowsError(try ReleaseNotesHTML(validating: "<a href=\"http://example.com\">x</a>")) { error in
            expectEqual(error as? ReleaseNotesHTMLValidationError, .insecureLinkTarget("http://example.com"))
        }
        expectThrowsError(try ReleaseNotesHTML(validating: "<a href=\"javascript:alert(1)\">x</a>")) { error in
            guard case .insecureLinkTarget = error as? ReleaseNotesHTMLValidationError else {
                return recordFailure("expected insecure link target, got \(error)")
            }
        }
        expectThrowsError(try ReleaseNotesHTML(validating: "<a>missing</a>")) { error in
            expectEqual(error as? ReleaseNotesHTMLValidationError, .missingLinkTarget)
        }
        expectNoThrow(try ReleaseNotesHTML(validating: "<a href=\"https://example.com/notes\">x</a>"))
    }

    @Test
    func testMismatchedAndUnclosedTagsAreRejected() {
        for html in ["<p><em>x</p></em>", "<p>x", "</p>", "<p><a href=\"https://example.com\"><a href=\"https://example.com\">x</a></a></p>"] {
            expectThrowsError(try ReleaseNotesHTML(validating: html)) { error in
                guard case .malformed = error as? ReleaseNotesHTMLValidationError else {
                    return recordFailure("expected malformed HTML for \(html), got \(error)")
                }
            }
        }
    }

    @Test
    func testEncodedLinkSchemeIsDecodedBeforeValidation() {
        for href in ["javascript&#58;alert(1)", "java&#x09;script:alert(1)"] {
            expectThrowsError(try ReleaseNotesHTML(validating: "<a href=\"\(href)\">x</a>")) { error in
                guard case .insecureLinkTarget = error as? ReleaseNotesHTMLValidationError else {
                    return recordFailure("expected insecure encoded link target, got \(error)")
                }
            }
        }
    }
}
