import Foundation
import ArcAliveUpdateCore

public enum KnownTestAnchors {
    // Public halves of the test-only roots in Tests/ArcAliveUpdateCoreTests/TestOnlyRootKeys.swift.
    public static let publicKeys: Set<String> = [
        "K2/1liyUA4cijjpgBgwSx49Tpo/MFJNNI6Gz+/8qlkQ=",
        "5iIuWPmgvFiUpP9bGoaHNF39dU0isvRaIJhqmTsNs88="
    ]
}

public enum RootKeyResolution {
    #if TESTING
    // Unit tests sign with throwaway roots; tests that need pinning pass `production` explicitly.
    public static let compiledProduction: [Ed25519PublicKey] = []
    #else
    public static let compiledProduction = TrustAnchors.production
    #endif

    public static func resolve(_ provided: [String], production: [Ed25519PublicKey] = compiledProduction) throws -> [Ed25519PublicKey] {
        let keys = try provided.map { encoded -> Ed25519PublicKey in
            guard let data = Data(base64Encoded: encoded), let key = try? Ed25519PublicKey(rawRepresentation: data) else {
                throw ReleaseToolError.invalidInput("root public keys must be base64 encoded 32 byte ed25519 keys")
            }
            return key
        }
        let resolved = keys.isEmpty ? production : keys
        guard resolved.count == 2, Set(resolved.map(\.base64Encoded)).count == 2 else {
            throw ReleaseToolError.invalidInput("exactly two distinct root public keys are required for client-equivalent verification")
        }
        let explicitTestAnchorPath = ProcessInfo.processInfo.environment["ARC_ALIVE_RELEASE_TOOL_TEST_ANCHORS"] == "1"
        let resolvedSet = Set(resolved.map(\.base64Encoded))
        for key in resolved where KnownTestAnchors.publicKeys.contains(key.base64Encoded) {
            guard explicitTestAnchorPath, resolvedSet == KnownTestAnchors.publicKeys else {
                throw ReleaseToolError.refusal("root public key \(key.base64Encoded) is a test-only anchor")
            }
        }
        if explicitTestAnchorPath && resolvedSet == KnownTestAnchors.publicKeys {
            return resolved
        }
        if !production.isEmpty {
            guard Set(resolved.map(\.base64Encoded)) == Set(production.map(\.base64Encoded)) else {
                throw ReleaseToolError.refusal("root public keys do not match the compiled-in production trust anchors")
            }
        }
        return resolved
    }
}

enum StrictValue {
    static func isBoolean(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, !isBoolean(number) else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double, abs(double) <= 9_007_199_254_740_991 else { return nil }
        return number.int64Value
    }

    static func rolloutPercent(_ value: Any?, field: String) throws -> Int {
        guard let number = integer(value), (0...100).contains(number) else {
            throw ReleaseToolError.invalidInput("\(field) must be an integer from 0 to 100")
        }
        return Int(number)
    }

    static func rolloutPercent(text: String, field: String) throws -> Int {
        guard let number = Int(text), (0...100).contains(number) else {
            throw ReleaseToolError.invalidInput("\(field) must be an integer from 0 to 100, got \(text)")
        }
        return number
    }

    static func serialList(_ value: Any?, field: String) throws -> [UInt64] {
        guard let value, !(value is NSNull) else { return [] }
        guard let array = value as? [Any] else {
            throw ReleaseToolError.invalidInput("\(field) must be an array of positive integer serials")
        }
        return try array.map { item in
            guard let number = integer(item), number > 0 else {
                throw ReleaseToolError.invalidInput("\(field) must be an array of positive integer serials")
            }
            return UInt64(number)
        }
    }

    static func optionalBool(_ value: Any?, field: String, default defaultValue: Bool) throws -> Bool {
        guard let value else { return defaultValue }
        guard isBoolean(value), let bool = value as? Bool else {
            throw ReleaseToolError.invalidInput("\(field) must be true or false")
        }
        return bool
    }
}
