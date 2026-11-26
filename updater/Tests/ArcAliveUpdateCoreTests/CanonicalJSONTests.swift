import Foundation
import Testing
@testable import ArcAliveUpdateCore

@Suite struct CanonicalJSONTests {
    @Test
    func testCanonicalEncodingSortsKeysAndUsesCompactJSON() throws {
        let encoded = try CanonicalJSON.encode([
            "z": 1,
            "a": ["x\n", true, NSNull()],
            "m": ["b": 2, "a": 1]
        ])
        expectEqual(
            String(data: encoded, encoding: .utf8),
            "{\"a\":[\"x\\n\",true,null],\"m\":{\"a\":1,\"b\":2},\"z\":1}"
        )
    }

    @Test
    func testCanonicalEncodingLeavesNonASCIIAndSlashUnescaped() throws {
        let encoded = try CanonicalJSON.encode(["path": "a/b", "snowman": "☃"])
        expectEqual(
            String(data: encoded, encoding: .utf8),
            "{\"path\":\"a/b\",\"snowman\":\"☃\"}"
        )
    }

    @Test
    func testCanonicalEncodingRejectsFractionalNumbers() {
        expectThrowsError(try CanonicalJSON.encode(["n": 1.5])) { error in
            expectEqual(error as? CanonicalJSONError, .unsupportedValue("non-integer or unsafe number"))
        }
    }
}
