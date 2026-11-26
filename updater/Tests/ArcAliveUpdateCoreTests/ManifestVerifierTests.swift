import XCTest
@testable import ArcAliveUpdateCore

final class ManifestVerifierTests: XCTestCase {
    func testValidChainVerifies() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let verified = try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        )

        XCTAssertEqual(verified.manifest.channel, "stable")
        XCTAssertEqual(verified.manifest.serial, 2_026_112_602)
        XCTAssertEqual(verified.signerKeyID, keys.releaseKeyID)
        XCTAssertEqual(verified.delegation.version, 1)
        XCTAssertEqual(verified.manifest.engines.count, 1)
        XCTAssertEqual(verified.manifest.runtimes.count, 1)
    }

    func testSpareRootAlsoVerifies() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationSigner: keys.root2)
        XCTAssertNoThrow(try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testWrongRootIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationSigner: keys.wrong)
        assertVerificationError(.delegationSignatureInvalid, try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testExpiredDelegationIsRejected() throws {
        let keys = try TestKeys.load()
        let delegation = TestVectors.delegationPayload(
            issued: "2026-01-01T00:00:00Z",
            expires: "2026-02-01T00:00:00Z",
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationPayload: delegation)
        assertVerificationError(.delegationExpired, try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testDelegationVersionRollbackIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        assertVerificationError(
            .delegationVersionRollback(found: 1, minimum: 2),
            try ManifestVerifier().verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now(), highestAcceptedDelegationVersion: 2)
            )
        )
    }

    func testExpiredManifestIsRejected() throws {
        let keys = try TestKeys.load()
        let manifest = TestVectors.manifestPayload(
            issued: "2026-01-01T00:00:00Z",
            expires: "2026-02-01T00:00:00Z"
        )
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        assertVerificationError(.manifestExpired, try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testManifestSerialRollbackIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        assertVerificationError(
            .manifestSerialRollback(found: 2_026_112_602, minimum: 2_026_112_603),
            try ManifestVerifier().verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now(), highestAcceptedManifestSerial: 2_026_112_603)
            )
        )
    }

    func testTamperedAssetFieldBreaksPayloadSignature() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let tampered = try TestVectors.tamperManifestAssetSHA256(in: envelope)
        assertVerificationError(
            .manifestSignatureInvalid(keys.releaseKeyID),
            try ManifestVerifier().verify(
                envelopeData: tampered,
                context: VerificationContext(now: TestVectors.now())
            )
        )
    }

    func testMalformedEnvelopeJSONIsRejected() throws {
        let malformed = Data("{ not json".utf8)
        XCTAssertThrowsError(try ManifestVerifier().verify(
            envelopeData: malformed,
            context: VerificationContext(now: TestVectors.now())
        )) { error in
            guard case .malformedEnvelope = error as? ManifestVerificationError else {
                return XCTFail("expected malformed envelope, got \(error)")
            }
        }
    }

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
        XCTAssertThrowsError(try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        )) { error in
            guard case .malformedManifest = error as? ManifestVerificationError else {
                return XCTFail("expected malformed manifest, got \(error)")
            }
        }
    }

    func testUnknownReleaseKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestKeyID: "00000000")
        assertVerificationError(.unknownReleaseKey("00000000"), try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testRevokedReleaseKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let delegation = TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey,
            revoked: [keys.releaseKeyID]
        )
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationPayload: delegation)
        assertVerificationError(.revokedReleaseKey(keys.releaseKeyID), try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testManifestSignedByWrongKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestSigner: keys.wrong)
        assertVerificationError(.manifestSignatureInvalid(keys.releaseKeyID), try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testInvalidAssetHashEncodingIsRejectedEvenWithValidSignature() throws {
        let keys = try TestKeys.load()
        var engine = TestVectors.engine()
        var asset = try XCTUnwrap(engine["asset"] as? [String: Any])
        asset["sha256"] = String(repeating: "A", count: 64)
        engine["asset"] = asset
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        assertVerificationError(
            .invalidManifest(field: "engines.asset.sha256", reason: "must be 64 lowercase hex characters"),
            try ManifestVerifier().verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now())
            )
        )
    }

    func testUnsupportedManifestSchemaIsRejected() throws {
        let keys = try TestKeys.load()
        let manifest = TestVectors.manifestPayload(schema: 2)
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        assertVerificationError(.unsupportedManifestSchema(2), try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testEqualHighWaterMarksAreAccepted() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        XCTAssertNoThrow(try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(
                now: TestVectors.now(),
                highestAcceptedManifestSerial: 2_026_112_602,
                highestAcceptedDelegationVersion: 1
            )
        ))
    }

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
        XCTAssertNotEqual(canonicalPayload, prettyPayload)
        let envelope = try TestVectors.envelope(
            keys: keys,
            delegationData: delegationData,
            payloadData: prettyPayload
        )
        XCTAssertNoThrow(try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        ))
    }

    func testMissingDelegationExpiryIsRejected() throws {
        let keys = try TestKeys.load()
        var delegation = TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        )
        delegation.removeValue(forKey: "expires")
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationPayload: delegation)
        XCTAssertThrowsError(try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
        )) { error in
            guard case .malformedDelegation = error as? ManifestVerificationError else {
                return XCTFail("expected malformed delegation, got \(error)")
            }
        }
    }
}
