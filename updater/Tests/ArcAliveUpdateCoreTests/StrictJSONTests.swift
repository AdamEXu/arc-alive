import Foundation
import Testing
@testable import ArcAliveUpdateCore

@Suite struct StrictJSONTests {
    @Test
    func testDuplicateTopLevelManifestKeyIsRejectedEvenWhenSigned() throws {
        let payload = try splice(canonicalManifest(), replacing: "{", with: #"{"serial":1,"#)
        try expectMalformedManifest(payload: payload)
    }

    @Test
    func testDuplicateKeySpelledWithEscapeIsRejected() throws {
        let payload = try splice(canonicalManifest(), replacing: "{", with: #"{"serial":1,"#)
        try expectMalformedManifest(payload: payload)
    }

    @Test
    func testNestedDuplicateKeyIsRejected() throws {
        let tampered = "\"sha256\":\"" + String(repeating: "d", count: 64) + "\",\"sha256\":\""
        let payload = try splice(canonicalManifest(), replacing: "\"sha256\":\"", with: tampered)
        try expectMalformedManifest(payload: payload)
    }

    @Test
    func testUTF16PayloadIsRejected() throws {
        let text = try #require(String(data: canonicalManifest(), encoding: .utf8))
        let payload = try #require(text.data(using: .utf16))
        try expectMalformedManifest(payload: payload)
    }

    @Test
    func testDuplicateDelegationKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let delegation = try CanonicalJSON.encode(TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        ))
        let duplicated = try splice(delegation, replacing: "{", with: #"{"version":9,"#)
        let envelope = try TestVectors.envelope(
            keys: keys,
            delegationData: duplicated,
            payloadData: canonicalManifest()
        )
        expectThrowsError(try verify(envelope)) { error in
            guard case .malformedDelegation = error as? ManifestVerificationError else {
                return recordFailure("expected malformed delegation, got \(error)")
            }
        }
    }

    @Test
    func testDuplicateEnvelopeKeyIsRejected() throws {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys)
        let other = #"{"payload":"\#(Data("{}".utf8).base64EncodedString())","#
        let duplicated = try splice(envelope, replacing: "{", with: other)
        expectThrowsError(try verify(duplicated)) { error in
            guard case .malformedEnvelope = error as? ManifestVerificationError else {
                return recordFailure("expected malformed envelope, got \(error)")
            }
        }
    }

    @Test
    func testSameKeyInSiblingObjectsIsAllowed() {
        expectEqual(StrictJSON.problem(in: Data(#"{"a":[{"k":1},{"k":2}],"b":{"k":"x\"k"}}"#.utf8)), nil)
    }

    private func canonicalManifest() throws -> Data {
        try CanonicalJSON.encode(TestVectors.manifestPayload())
    }

    private func splice(_ data: Data, replacing target: String, with replacement: String) throws -> Data {
        let text = try #require(String(data: data, encoding: .utf8))
        let range = try #require(text.range(of: target))
        return Data(text.replacingCharacters(in: range, with: replacement).utf8)
    }

    private func verify(_ envelope: Data) throws -> VerifiedManifest {
        try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: "stable")
        )
    }

    private func expectMalformedManifest(payload: Data) throws {
        let keys = try TestKeys.load()
        let delegation = try CanonicalJSON.encode(TestVectors.delegationPayload(
            releaseKeyID: keys.releaseKeyID,
            releasePublicKey: keys.release.publicKey
        ))
        let envelope = try TestVectors.envelope(keys: keys, delegationData: delegation, payloadData: payload)
        expectThrowsError(try verify(envelope)) { error in
            guard case .malformedManifest = error as? ManifestVerificationError else {
                return recordFailure("expected malformed manifest, got \(error)")
            }
        }
    }
}
