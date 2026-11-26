import Foundation
import Testing
@testable import ArcAliveUpdateCore

@Suite struct ManifestVerifierTests {
    @Test
    func testValidChainVerifies() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let verified = try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        )

        expectEqual(verified.manifest.channel, "stable")
        expectEqual(verified.manifest.serial, 2_026_112_602)
        expectEqual(verified.signerKeyID, keys.releaseKeyID)
        expectEqual(verified.delegation.version, 1)
        expectEqual(verified.manifest.engines.count, 1)
        expectEqual(verified.manifest.runtimes.count, 1)
    }

    @Test
    func testSpareRootAlsoVerifies() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationSigner: keys.root2)
        expectNoThrow(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testWrongRootIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationSigner: keys.wrong)
        assertVerificationError(.delegationSignatureInvalid, try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testExpiredDelegationIsRejected() throws {
        let keys = try TestKeys.load()
        let delegation = TestVectors.delegationPayload(
            issued: "2026-01-01T00:00:00Z",
            expires: "2026-02-01T00:00:00Z",
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationPayload: delegation)
        assertVerificationError(.delegationExpired, try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testDelegationVersionRollbackIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        assertVerificationError(
            .delegationVersionRollback(found: 1, minimum: 2),
            try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now(), highestAcceptedDelegationVersion: 2)
            )
        )
    }

    @Test
    func testExpiredManifestIsRejected() throws {
        let keys = try TestKeys.load()
        let manifest = TestVectors.manifestPayload(
            issued: "2026-01-01T00:00:00Z",
            expires: "2026-02-01T00:00:00Z"
        )
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        assertVerificationError(.manifestExpired, try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testManifestSerialRollbackIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        assertVerificationError(
            .manifestSerialRollback(found: 2_026_112_602, minimum: 2_026_112_603),
            try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now(), highestAcceptedManifestSerial: 2_026_112_603)
            )
        )
    }

    @Test
    func testTamperedAssetFieldBreaksPayloadSignature() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let tampered = try TestVectors.tamperManifestAssetSHA256(in: envelope)
        assertVerificationError(
            .manifestSignatureInvalid(keys.releaseKeyID),
            try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                envelopeData: tampered,
                context: VerificationContext(now: TestVectors.now())
            )
        )
    }

    @Test
    func testMalformedEnvelopeJSONIsRejected() throws {
        let malformed = Data("{ not json".utf8)
        expectThrowsError(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: malformed,
            context: VerificationContext(now: TestVectors.now())
        )) { error in
            guard case .malformedEnvelope = error as? ManifestVerificationError else {
                return recordFailure("expected malformed envelope, got \(error)")
            }
        }
    }

    @Test
    func testMalformedManifestJSONIsRejected() throws {
        let keys = try TestKeys.load()
        let delegation = TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        let delegationData = try CanonicalJSON.encode(delegation)
        let badPayload = Data("{ not json".utf8)
        let envelope = try TestVectors.envelope(
            keys: keys,
            delegationData: delegationData,
            payloadData: badPayload
        )
        expectThrowsError(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        )) { error in
            guard case .malformedManifest = error as? ManifestVerificationError else {
                return recordFailure("expected malformed manifest, got \(error)")
            }
        }
    }

    @Test
    func testUnknownReleaseKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestKeyID: "00000000")
        assertVerificationError(.unknownReleaseKey("00000000"), try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testRevokedReleaseKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let delegation = TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey,
            revoked: [keys.releaseKeyID]
        )
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationPayload: delegation)
        assertVerificationError(.revokedReleaseKey(keys.releaseKeyID), try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testManifestSignedByWrongKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestSigner: keys.wrong)
        assertVerificationError(.manifestSignatureInvalid(keys.releaseKeyID), try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testInvalidAssetHashEncodingIsRejectedEvenWithValidSignature() throws {
        let keys = try TestKeys.load()
        var engine = TestVectors.engine()
        var asset = try requireUnwrapped(engine["asset"] as? [String: Any])
        asset["sha256"] = String(repeating: "A", count: 64)
        engine["asset"] = asset
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        assertVerificationError(
            .invalidManifest(field: "engines.asset.sha256", reason: "must be 64 lowercase hex characters"),
            try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now())
            )
        )
    }

    @Test
    func testUnsupportedManifestSchemaIsRejected() throws {
        let keys = try TestKeys.load()
        let manifest = TestVectors.manifestPayload(schema: 2)
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        assertVerificationError(.unsupportedManifestSchema(2), try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testEqualHighWaterMarksAreAccepted() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        expectNoThrow(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(
                now: TestVectors.now(),
                highestAcceptedManifestSerial: 2_026_112_602,
                highestAcceptedDelegationVersion: 1
            )
        ))
    }

    @Test
    func testNonCanonicalPayloadBytesVerifyAsOpaqueSignedBytes() throws {
        let keys = try TestKeys.load()
        let delegation = TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        let delegationData = try CanonicalJSON.encode(delegation)
        let canonicalPayload = try CanonicalJSON.encode(TestVectors.manifestPayload())
        let object = try JSONSerialization.jsonObject(with: canonicalPayload)
        let prettyPayload = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
        expectNotEqual(canonicalPayload, prettyPayload)
        let envelope = try TestVectors.envelope(
            keys: keys,
            delegationData: delegationData,
            payloadData: prettyPayload
        )
        expectNoThrow(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    @Test
    func testMissingDelegationExpiryIsRejected() throws {
        let keys = try TestKeys.load()
        var delegation = TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        delegation.removeValue(forKey: "expires")
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationPayload: delegation)
        expectThrowsError(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        )) { error in
            guard case .malformedDelegation = error as? ManifestVerificationError else {
                return recordFailure("expected malformed delegation, got \(error)")
            }
        }
    }

    @Test
    func testProductionAnchorsNeverIncludeTestKeys() throws {
        let keys = try TestKeys.load()
        let testPublicKeys = [keys.root1, keys.root2, keys.release, keys.wrong].map(\.publicKey.rawRepresentation)
        for anchor in TrustAnchors.production {
            expectEqual(testPublicKeys.contains(anchor.rawRepresentation), false, "test key in production anchors")
        }
    }

    @Test
    func testProductionAnchorsRejectTestSignedManifest() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        assertVerificationError(.delegationSignatureInvalid, try ManifestVerifier(rootKeys: TrustAnchors.production).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }
}
