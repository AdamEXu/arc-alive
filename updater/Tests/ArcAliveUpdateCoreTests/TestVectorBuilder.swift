import CryptoKit
import Foundation
import Testing
@testable import ArcAliveUpdateCore

struct TestKeys {
    let root1: Curve25519.Signing.PrivateKey
    let root2: Curve25519.Signing.PrivateKey
    let release: Curve25519.Signing.PrivateKey
    let wrong: Curve25519.Signing.PrivateKey
    let releaseKeyID: String

    static func load(file: StaticString = #filePath, line: UInt = #line) throws -> TestKeys {
        let url = try requireUnwrapped(
            Bundle.module.url(forResource: "test-only-ed25519-keys", withExtension: "json", subdirectory: "Fixtures"),
            file: file,
            line: line
        )
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = try requireUnwrapped(object?["keys"] as? [String: Any], file: file, line: line)

        func privateKey(_ name: String) throws -> Curve25519.Signing.PrivateKey {
            let entry = try requireUnwrapped(keys[name] as? [String: String], file: file, line: line)
            let privateBase64 = try requireUnwrapped(entry["private"], file: file, line: line)
            let publicBase64 = try requireUnwrapped(entry["public"], file: file, line: line)
            let privateData = try requireUnwrapped(Data(base64Encoded: privateBase64), file: file, line: line)
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateData)
            expectEqual(key.publicKey.rawRepresentation.base64EncodedString(), publicBase64, file: file, line: line)
            return key
        }

        let release = try privateKey("release")
        let releasePublic = try Ed25519PublicKey(rawRepresentation: release.publicKey.rawRepresentation)
        return TestKeys(
            root1: try privateKey("root1"),
            root2: try privateKey("root2"),
            release: release,
            wrong: try privateKey("wrong"),
            releaseKeyID: releasePublic.suggestedKeyID
        )
    }
}

enum TestVectors {
    static let releaseID = "2026.48.1"
    static let installID = "00000000-0000-4000-8000-000000000001"
    static let engineSerial: UInt64 = 2_026_112_601
    static let previousEngineSerial: UInt64 = 2_026_111_901
    static let runtimeSerial: UInt64 = 14

    static func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }

    static func now() -> Date {
        date("2026-12-01T00:00:00Z")
    }

    static func asset(
        size: UInt64 = 1_000_000,
        sha256: String = String(repeating: "a", count: 64),
        unpackedSize: UInt64 = 2_000_000,
        treeSHA256: String = String(repeating: "b", count: 64)
    ) -> [String: Any] {
        [
            "urls": ["https://github.com/OWNER/REPO/releases/download/test/asset.zip"],
            "format": "zip",
            "size": size,
            "sha256": sha256,
            "unpacked_size": unpackedSize,
            "tree_sha256": treeSHA256,
            "signer": [
                "kind": "self-signed",
                "cert_sha1": String(repeating: "c", count: 40)
            ]
        ]
    }

    static func engine(
        serial: UInt64 = engineSerial,
        chromium: String = "159.0.8154.34",
        architectures: [String] = ["arm64"],
        minimumMacOS: String = "12.0",
        runtimeMinimum: UInt64 = 12,
        shellFormats: [Int] = [2],
        arcBuilds: [UInt64] = [91540],
        sameProfileAs: [UInt64] = []
    ) -> [String: Any] {
        [
            "serial": serial,
            "name": "\(chromium)-r2",
            "chromium": chromium,
            "arch": architectures,
            "min_macos": minimumMacOS,
            "requires": [
                "runtime_min": runtimeMinimum,
                "shell_formats": shellFormats,
                "arc_builds": arcBuilds
            ],
            "same_profile_as": sameProfileAs,
            "asset": asset()
        ]
    }

    static func runtime(
        serial: UInt64 = runtimeSerial,
        shellFormats: [Int] = [2]
    ) -> [String: Any] {
        [
            "serial": serial,
            "version": "1.4.0",
            "requires": ["shell_formats": shellFormats],
            "asset": asset(size: 900_000, unpackedSize: 1_800_000)
        ]
    }

    static func delegationPayload(
        version: UInt64 = 1,
        issued: String = "2026-11-28T00:00:00Z",
        expires: String = "2027-02-01T00:00:00Z",
        releaseKeyID: String,
        releasePublicKey: Curve25519.Signing.PublicKey,
        revoked: [String] = []
    ) -> [String: Any] {
        [
            "version": version,
            "issued": issued,
            "expires": expires,
            "release_keys": [[
                "keyid": releaseKeyID,
                "ed25519": releasePublicKey.rawRepresentation.base64EncodedString()
            ]],
            "revoked": revoked
        ]
    }

    static func manifestPayload(
        schema: Int = 1,
        channel: String = "stable",
        serial: UInt64 = 2_026_112_602,
        issued: String = "2026-11-26T18:00:00Z",
        expires: String = "2027-01-25T18:00:00Z",
        releaseID: String = releaseID,
        releaseEngine: UInt64 = engineSerial,
        releaseRuntime: UInt64 = runtimeSerial,
        rolloutPercent: Int = 100,
        rolloutAppliesToManualChecks: Bool = false,
        critical: Bool = false,
        engines: [[String: Any]]? = nil,
        runtimes: [[String: Any]]? = nil,
        holds: [UInt64] = [],
        rollback: [String: UInt64]? = nil
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "schema": schema,
            "channel": channel,
            "serial": serial,
            "issued": issued,
            "expires": expires,
            "manifest_urls": ["https://updates.example.org/v1/stable.json"],
            "info_url": "https://github.com/OWNER/REPO/releases",
            "installer_url": "https://github.com/OWNER/REPO/releases/latest",
            "release": [
                "id": releaseID,
                "engine": releaseEngine,
                "runtime": releaseRuntime,
                "rollout_percent": rolloutPercent,
                "rollout_applies_to_manual_checks": rolloutAppliesToManualChecks,
                "critical": critical
            ],
            "engines": engines ?? [engine()],
            "runtimes": runtimes ?? [runtime()],
            "holds": holds
        ]
        if let rollback {
            payload["rollback"] = rollback
        } else {
            payload["rollback"] = NSNull()
        }
        return payload
    }

    static func signedEnvelope(
        keys: TestKeys,
        delegationPayload: [String: Any]? = nil,
        manifestPayload: [String: Any]? = nil,
        delegationSigner: Curve25519.Signing.PrivateKey? = nil,
        manifestSigner: Curve25519.Signing.PrivateKey? = nil,
        manifestKeyID: String? = nil
    ) throws -> Data {
        let delegation = delegationPayload ?? self.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        let manifest = manifestPayload ?? self.manifestPayload()
        let delegationData = try CanonicalJSON.encode(delegation)
        let payloadData = try CanonicalJSON.encode(manifest)
        return try envelope(
            keys: keys,
            delegationData: delegationData,
            payloadData: payloadData,
            delegationSigner: delegationSigner,
            manifestSigner: manifestSigner,
            manifestKeyID: manifestKeyID
        )
    }

    static func envelope(
        keys: TestKeys,
        delegationData: Data,
        payloadData: Data,
        delegationSigner: Curve25519.Signing.PrivateKey? = nil,
        manifestSigner: Curve25519.Signing.PrivateKey? = nil,
        manifestKeyID: String? = nil
    ) throws -> Data {
        let root = delegationSigner ?? keys.root1
        let release = manifestSigner ?? keys.release
        let delegationSignature = try root.signature(for: delegationData)
        let manifestSignature = try release.signature(for: payloadData)
        return try CanonicalJSON.encode([
            "arc_alive_update": 1,
            "delegation": [
                "payload": delegationData.base64EncodedString(),
                "sig": delegationSignature.base64EncodedString()
            ],
            "payload": payloadData.base64EncodedString(),
            "signatures": [[
                "keyid": manifestKeyID ?? keys.releaseKeyID,
                "sig": manifestSignature.base64EncodedString()
            ]]
        ])
    }

    static func tamperManifestAssetSHA256(in envelopeData: Data) throws -> Data {
        var envelope = try requireUnwrapped(JSONSerialization.jsonObject(with: envelopeData) as? [String: Any])
        let payloadBase64 = try requireUnwrapped(envelope["payload"] as? String)
        let payloadData = try requireUnwrapped(Data(base64Encoded: payloadBase64))
        var payload = try requireUnwrapped(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        var engines = try requireUnwrapped(payload["engines"] as? [[String: Any]])
        var engine = try requireUnwrapped(engines.first)
        var asset = try requireUnwrapped(engine["asset"] as? [String: Any])
        asset["sha256"] = String(repeating: "d", count: 64)
        engine["asset"] = asset
        engines[0] = engine
        payload["engines"] = engines
        envelope["payload"] = try JSONSerialization.data(withJSONObject: payload).base64EncodedString()
        return try JSONSerialization.data(withJSONObject: envelope)
    }
}

func assertVerificationError(
    _ expected: ManifestVerificationError,
    _ expression: @autoclosure () throws -> VerifiedManifest,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    expectThrowsError(try expression(), file: file, line: line) { error in
        expectEqual(error as? ManifestVerificationError, expected, file: file, line: line)
    }
}
