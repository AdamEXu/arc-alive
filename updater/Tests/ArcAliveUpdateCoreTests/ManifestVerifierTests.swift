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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        ))
    }

    @Test
    func testWrongRootIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, delegationSigner: keys.wrong)
        assertVerificationError(.delegationSignatureInvalid, try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
                context: VerificationContext(now: TestVectors.now(), channel: "stable", highestAcceptedDelegationVersion: 2)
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
                context: VerificationContext(now: TestVectors.now(), channel: "stable", highestAcceptedManifestSerial: 2_026_112_603)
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
                context: VerificationContext(now: TestVectors.now(), channel: "stable")
            )
        )
    }

    @Test
    func testMalformedEnvelopeJSONIsRejected() throws {
        let malformed = Data("{ not json".utf8)
        expectThrowsError(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: malformed,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        ))
    }

    @Test
    func testManifestSignedByWrongKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestSigner: keys.wrong)
        assertVerificationError(.manifestSignatureInvalid(keys.releaseKeyID), try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
                context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
                channel: "stable",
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        ))
    }

    @Test
    func testUnknownEntryValuesAreToleratedAsUnsupportedValues() throws {
        let keys = try TestKeys.load()
        var engine = TestVectors.engine(architectures: ["arm64", "riscv64"])
        var asset = try requireUnwrapped(engine["asset"] as? [String: Any])
        var signer = try requireUnwrapped(asset["signer"] as? [String: Any])
        asset["format"] = "zip+zstd"
        signer["kind"] = "developer-id"
        asset["signer"] = signer
        engine["asset"] = asset
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)

        let verified = try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        )
        let decoded = try requireUnwrapped(verified.manifest.engines.first)
        expectEqual(decoded.architectures, [.arm64, .unknown("riscv64")])
        expectEqual(decoded.asset.format, .unknown("zip+zstd"))
        expectEqual(decoded.asset.signer.kind, .unknown("developer-id"))
        expectEqual(decoded.isSupported, false)
    }

    @Test
    func testNonStringEntryValuesRemainInvalid() throws {
        let keys = try TestKeys.load()
        var engine = TestVectors.engine()
        var asset = try requireUnwrapped(engine["asset"] as? [String: Any])
        asset["format"] = 7
        engine["asset"] = asset
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)

        expectThrowsError(try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        )) { error in
            guard case .malformedManifest = error as? ManifestVerificationError else {
                return recordFailure("expected malformed manifest, got \(error)")
            }
        }
    }

    @Test
    func testEmptyEntryValuesRemainInvalid() throws {
        let keys = try TestKeys.load()
        var engine = TestVectors.engine(architectures: [""])
        var asset = try requireUnwrapped(engine["asset"] as? [String: Any])
        asset["format"] = ""
        engine["asset"] = asset
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)

        assertVerificationError(
            .invalidManifest(field: "engines.arch", reason: "must list nonempty architecture names"),
            try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now(), channel: "stable")
            )
        )
    }

    @Test
    func testReleaseDisplayFieldsUseDocumentedDefaultsWhenAbsent() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let verified = try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        )

        expectEqual(verified.manifest.release.build, TestVectors.engineSerial)
        expectEqual(verified.manifest.release.title, "Arc Alive \(TestVectors.releaseID)")
        expectEqual(verified.manifest.release.notesHTML, nil)
        expectEqual(verified.manifest.release.notesURL, ReleaseDescriptor.defaultNotesURL)
    }

    @Test
    func testReleaseDisplayFieldsAreExposedAsTypedValues() throws {
        let keys = try TestKeys.load()
        let html = "<h2>Chromium</h2><ul><li><a href=\"https://example.com/notes\">Details</a></li></ul>"
        let manifest = try manifestWithReleaseFields(TestVectors.manifestPayload(), [
            "build": UInt64(2_026_112_699),
            "title": "Custom title",
            "notes_html": html,
            "notes_url": "https://example.com/release-notes/2026.48.1/"
        ])
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        let verified = try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        )

        expectEqual(verified.manifest.release.build, 2_026_112_699)
        expectEqual(verified.manifest.release.title, "Custom title")
        expectEqual(verified.manifest.release.notesHTML?.html, html)
        expectEqual(verified.manifest.release.notesURL.absoluteString, "https://example.com/release-notes/2026.48.1/")
    }

    @Test
    func testInvalidReleaseDisplayFieldsAreRejected() throws {
        let keys = try TestKeys.load()
        let cases: [(String, [String: Any], String)] = [
            ("release.build", ["build": UInt64(0)], "must be positive"),
            ("release.title", ["title": ""], "must not be empty"),
            ("release.notes_html", ["notes_html": "<script>alert(1)</script>"], "disallowed element <script>"),
            ("release.notes_html", ["notes_html": String(repeating: "a", count: 32 * 1024 + 1)], "exceeds 32 KB size limit (32769 bytes)"),
            ("release.notes_url", ["notes_url": "http://example.com/notes"], "must be a valid https URL")
        ]
        for (field, fields, reason) in cases {
            let manifest = try manifestWithReleaseFields(TestVectors.manifestPayload(), fields)
            let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
            assertVerificationError(
                .invalidManifest(field: field, reason: reason),
                try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                    envelopeData: envelope,
                    context: VerificationContext(now: TestVectors.now(), channel: "stable")
                )
            )
        }
    }

    @Test
    func testDelegationExpiryIsExposedForLapseWarnings() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let verified = try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        )

        expectEqual(verified.delegationExpiresAt, TestVectors.date("2027-02-01T00:00:00Z"))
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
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
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        ))
    }

    @Test
    func testOtherChannelIsRejectedBeforeItCanRaiseTheSerialHighWaterMark() throws {
        let keys = try TestKeys.load()
        let beta = TestVectors.manifestPayload(channel: "beta", serial: 2_026_120_901)
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: beta)
        assertVerificationError(
            .channelMismatch(expected: "stable", found: "beta"),
            try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
                envelopeData: envelope,
                context: VerificationContext(now: TestVectors.now(), channel: "stable")
            )
        )
    }
}
