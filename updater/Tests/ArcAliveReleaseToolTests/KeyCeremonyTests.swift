import CryptoKit
import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveReleaseTool

@Test func keyGenerationWritesPrivateKeysOutsideRepositoryAndPrintsAnchors() throws {
    let root = try releaseTemporaryDirectory("keys")
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = try releaseSymlinkedWorkspace(root)
    let repository = workspace.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let output = workspace.appendingPathComponent("owner-keys", isDirectory: true)

    let result = try KeyCeremony.generate(
        outputDirectory: output,
        repositoryRoot: repository,
        now: try releaseRequire(RFC3339.parse("2026-11-26T18:00:00Z"))
    )
    releaseExpectEqual(result.rootKeyFiles.count, 2)
    releaseExpectEqual(result.rootPublicKeys.count, 2)
    releaseExpectTrue(result.trustAnchorsSwift.contains("TrustAnchors"))
    releaseExpectTrue(result.trustAnchorsSwift.contains(result.rootPublicKeys[0]))
    releaseExpectTrue(!result.trustAnchorsSwift.contains("ed25519_private"))

    for path in result.rootKeyFiles + [result.releaseKeyFile] {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        releaseExpectEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let object = try jsonObject(at: URL(fileURLWithPath: path))
        let privateBase64 = try releaseRequire(object["ed25519_private"] as? String)
        let publicBase64 = try releaseRequire(object["ed25519_public"] as? String)
        let privateData = try releaseRequire(Data(base64Encoded: privateBase64))
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateData)
        releaseExpectEqual(key.publicKey.rawRepresentation.base64EncodedString(), publicBase64)
    }

    releaseExpectThrows(try KeyCeremony.generate(outputDirectory: repository.appendingPathComponent("keys", isDirectory: true), repositoryRoot: repository)) { error in
        releaseExpectTrue(String(describing: error).contains("must not be written inside the repository"))
    }
}

@Test func delegationSigningVerifiesAndVersionBumpAndRevocationWork() throws {
    let root = try releaseTemporaryDirectory("delegation")
    defer { try? FileManager.default.removeItem(at: root) }
    let output = root.appendingPathComponent("keys", isDirectory: true)
    let generated = try KeyCeremony.generate(outputDirectory: output, repositoryRoot: root.appendingPathComponent("repo", isDirectory: true))
    let rootKey = URL(fileURLWithPath: generated.rootKeyFiles[0])
    let releaseKey = URL(fileURLWithPath: generated.releaseKeyFile)
    let rootMaterial = try KeyCeremony.readPrivateKey(at: rootKey)
    let releaseMaterial = try KeyCeremony.readPrivateKey(at: releaseKey)

    let signedFile = root.appendingPathComponent("delegation.json")
    let issued = try releaseRequire(RFC3339.parse("2026-11-28T00:00:00Z"))
    let first = try KeyCeremony.signDelegation(
        rootKeyFile: rootKey,
        releaseKeyFiles: [releaseKey],
        version: 1,
        lifetimeMonths: 18,
        issued: issued,
        outputFile: signedFile
    )
    releaseExpectEqual(first.version, 1)
    releaseExpectEqual(first.releaseKeyIDs, [releaseMaterial.keyID])
    releaseExpectTrue(FileManager.default.fileExists(atPath: signedFile.path))

    let payloadBase64 = try releaseRequire(first.signedObject["payload"] as? String)
    let signatureBase64 = try releaseRequire(first.signedObject["sig"] as? String)
    let payload = try releaseRequire(Data(base64Encoded: payloadBase64))
    let signature = try releaseRequire(Data(base64Encoded: signatureBase64))
    let rootPublic = try Curve25519.Signing.PublicKey(rawRepresentation: rootMaterial.publicKey.rawRepresentation)
    releaseExpectTrue(rootPublic.isValidSignature(signature, for: payload))
    let payloadObject = try releaseRequire(JSONSerialization.jsonObject(with: payload) as? [String: Any])
    releaseExpectEqual(payloadObject["expires"] as? String, "2028-05-28T00:00:00Z")

    let oldReleaseKeyID = releaseMaterial.keyID
    let otherOutput = root.appendingPathComponent("other-keys", isDirectory: true)
    let other = try KeyCeremony.generate(outputDirectory: otherOutput, repositoryRoot: root.appendingPathComponent("repo", isDirectory: true))
    let second = try KeyCeremony.signDelegation(
        rootKeyFile: rootKey,
        releaseKeyFiles: [URL(fileURLWithPath: other.releaseKeyFile)],
        bumpFrom: signedFile,
        lifetimeMonths: 12,
        revokedKeyIDs: [oldReleaseKeyID],
        issued: issued
    )
    releaseExpectEqual(second.version, 2)
    releaseExpectEqual(second.revokedKeyIDs, [oldReleaseKeyID])

    releaseExpectThrows(try KeyCeremony.signDelegation(
        rootKeyFile: rootKey,
        releaseKeyFiles: [releaseKey],
        version: 1,
        lifetimeMonths: 6,
        issued: issued
    )) { error in
        releaseExpectTrue(String(describing: error).contains("12 to 24 months"))
    }
}

@Test func keysCLIOutputsPublicMetadataWithoutPrivateKeys() throws {
    let root = try releaseTemporaryDirectory("keys-cli")
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = root.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let output = root.appendingPathComponent("keys", isDirectory: true)

    let text = try ArcAliveReleaseToolCLI.run(arguments: [
        "keys", "generate", "--output", output.path, "--repo-root", repository.path
    ])
    let object = try releaseRequire(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    releaseExpectEqual(object["ok"] as? Bool, true)
    releaseExpectTrue((object["root_public_keys"] as? [String])?.count == 2)
    releaseExpectTrue(!text.contains("ed25519_private"))
    let trust = try releaseRequire(object["trust_anchors_swift"] as? String)
    releaseExpectTrue(trust.contains("Ed25519PublicKey"))
}
