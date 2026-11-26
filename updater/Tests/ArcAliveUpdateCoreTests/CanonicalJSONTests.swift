import XCTest
@testable import ArcAliveUpdateCore

final class CanonicalJSONTests: XCTestCase {
    func testCanonicalEncodingSortsKeysAndUsesCompactJSON() throws {
        let encoded = try CanonicalJSON.encode([
            "z": 1,
            "a": ["x\n", true, NSNull()],
            "m": ["b": 2, "a": 1]
        ])
        XCTAssertEqual(
            String(data: encoded, encoding: .utf8),
            "{\"a\":[\"x\\n\",true,null],\"m\":{\"a\":1,\"b\":2},\"z\":1}"
        )
    }

    func testCanonicalEncodingLeavesNonASCIIAndSlashUnescaped() throws {
        let encoded = try CanonicalJSON.encode(["path": "a/b", "snowman": "☃"])
        XCTAssertEqual(
            String(data: encoded, encoding: .utf8),
            "{\"path\":\"a/b\",\"snowman\":\"☃\"}"
        )
    }

    func testCanonicalEncodingRejectsFractionalNumbers() {
        XCTAssertThrowsError(try CanonicalJSON.encode(["n": 1.5])) { error in
            XCTAssertEqual(error as? CanonicalJSONError, .unsupportedValue("non-integer or unsafe number"))
        }
    }
}
