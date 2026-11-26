import CryptoKit
import Foundation

public enum UpdateKeyError: Error, Equatable {
    case invalidKeyLength(Int)
    case invalidBase64
}

public struct Ed25519PublicKey: Equatable, Sendable {
    public let rawRepresentation: Data

    public init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else {
            throw UpdateKeyError.invalidKeyLength(rawRepresentation.count)
        }
        self.rawRepresentation = rawRepresentation
    }

    public init(base64Encoded string: String) throws {
        guard let data = Data(base64Encoded: string) else {
            throw UpdateKeyError.invalidBase64
        }
        try self.init(rawRepresentation: data)
    }

    public var base64Encoded: String {
        rawRepresentation.base64EncodedString()
    }

    public var suggestedKeyID: String {
        Hex.encode(Data(SHA256.hash(data: rawRepresentation)).prefix(4))
    }
}

public enum TestOnlyRootKeys {
    public static let trustAnchorLabel = "TEST ONLY ROOT KEYS - NOT FOR PRODUCTION"

    public static let primary = try! Ed25519PublicKey(
        base64Encoded: "K2/1liyUA4cijjpgBgwSx49Tpo/MFJNNI6Gz+/8qlkQ="
    )

    public static let spare = try! Ed25519PublicKey(
        base64Encoded: "5iIuWPmgvFiUpP9bGoaHNF39dU0isvRaIJhqmTsNs88="
    )

    public static let all = [primary, spare]
}

enum Hex {
    static func encode(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isLowercaseHex(_ string: String, length: Int) -> Bool {
        guard string.count == length else { return false }
        return string.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) ||
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
        }
    }
}
