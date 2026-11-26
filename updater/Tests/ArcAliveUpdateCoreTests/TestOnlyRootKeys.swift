import Foundation
@testable import ArcAliveUpdateCore

enum TestOnlyRootKeys {
    static let primary = try! Ed25519PublicKey(
        base64Encoded: "K2/1liyUA4cijjpgBgwSx49Tpo/MFJNNI6Gz+/8qlkQ="
    )

    static let spare = try! Ed25519PublicKey(
        base64Encoded: "5iIuWPmgvFiUpP9bGoaHNF39dU0isvRaIJhqmTsNs88="
    )

    static let all = [primary, spare]
}
