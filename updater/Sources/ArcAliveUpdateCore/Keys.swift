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

public enum TrustAnchors {
    // Release builds must replace this with the two offline root public keys. An empty list makes every
    // manifest fail verification, so a build that ships without real anchors cannot accept any update.
    public static let production: [Ed25519PublicKey] = []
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
