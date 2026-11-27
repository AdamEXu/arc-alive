import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveReleaseTool

private func signInitial(_ fixture: ManifestFixture, description: URL? = nil, output: URL, serial: UInt64) throws -> ManifestSignResult {
    try ManifestAuthoring.update(
        descriptionFile: description ?? fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: output,
        payloadOutput: nil,
        serial: serial,
        dryRun: false,
        initialRelease: true
    )
}

private func rewriteDescription(_ fixture: ManifestFixture, to url: URL, change: (inout [String: Any]) -> Void) throws -> URL {
    var object = try jsonObject(at: fixture.descriptionFile)
    change(&object)
    try writeJSONObject(object, to: url)
    return url
}

@Test func manifestAuthoringRequiresExistingEnvelopeUnlessInitial() throws {
    let root = try releaseTemporaryDirectory("require-existing")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    releaseExpectThrows(try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: root.appendingPathComponent("beta.json"),
        payloadOutput: nil,
        serial: nil,
        dryRun: true
    )) { error in
        releaseExpectTrue(String(describing: error).contains("--existing"))
    }
    releaseExpectThrows(try ArcAliveReleaseToolCLI.run(arguments: [
        "manifest", "sign",
        "--payload", fixture.descriptionFile.path,
        "--delegation", fixture.delegationFile.path,
        "--release-key", fixture.releaseKeyFile.path,
        "--root-public-key", fixture.rootPublicKeys[0],
        "--root-public-key", fixture.rootPublicKeys[1],
        "--output", root.appendingPathComponent("x.json").path,
        "--dry-run"
    ])) { error in
        releaseExpectTrue(String(describing: error).contains("--initial"))
    }
}

@Test func manifestAuthoringRefusesExistingEnvelopeFromAnotherChannel() throws {
    let root = try releaseTemporaryDirectory("cross-channel")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    let beta = root.appendingPathComponent("beta.json")
    _ = try signInitial(fixture, output: beta, serial: 2_026_112_605)
    let stableDescription = try rewriteDescription(fixture, to: root.appendingPathComponent("stable-description.json")) { object in
        object["channel"] = "stable"
        var release = object["release"] as? [String: Any] ?? [:]
        release["build"] = 202604802
        object["release"] = release
    }
    releaseExpectThrows(try ManifestAuthoring.update(
        descriptionFile: stableDescription,
        existingEnvelope: beta,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: root.appendingPathComponent("stable.json"),
        payloadOutput: nil,
        serial: nil,
        dryRun: true
    )) { error in
        releaseExpectTrue(String(describing: error).contains("beta envelope"))
    }
    releaseExpectThrows(try ManifestAuthoring.mutate(
        existingEnvelope: beta,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: root.appendingPathComponent("stable.json"),
        payloadOutput: nil,
        rolloutPercent: 100,
        holdSerials: [],
        channel: "stable",
        serial: nil,
        dryRun: true
    )) { error in
        releaseExpectTrue(String(describing: error).contains("manifest update"))
    }
}

@Test func malformedRolloutAndHoldsAreRefusedInsteadOfDefaulting() throws {
    let root = try releaseTemporaryDirectory("strict-values")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    let envelope = root.appendingPathComponent("beta.json")
    _ = try signInitial(fixture, output: envelope, serial: 500)

    releaseExpectThrows(try ArcAliveReleaseToolCLI.run(arguments: [
        "manifest", "promote",
        "--existing", envelope.path,
        "--delegation", fixture.delegationFile.path,
        "--release-key", fixture.releaseKeyFile.path,
        "--root-public-key", fixture.rootPublicKeys[0],
        "--root-public-key", fixture.rootPublicKeys[1],
        "--rollout-percent", "1O",
        "--output", root.appendingPathComponent("next.json").path,
        "--dry-run"
    ])) { error in
        releaseExpectTrue(String(describing: error).contains("--rollout-percent"))
    }

    let stringHolds = try rewriteDescription(fixture, to: root.appendingPathComponent("holds.json")) { object in
        object["holds"] = ["2026112601"]
    }
    releaseExpectThrows(try signInitial(fixture, description: stringHolds, output: root.appendingPathComponent("h.json"), serial: 1)) { error in
        releaseExpectTrue(String(describing: error).contains("holds"))
    }
    let stringRollout = try rewriteDescription(fixture, to: root.appendingPathComponent("rollout.json")) { object in
        var release = object["release"] as? [String: Any] ?? [:]
        release["rollout_percent"] = "10"
        object["release"] = release
    }
    releaseExpectThrows(try signInitial(fixture, description: stringRollout, output: root.appendingPathComponent("r.json"), serial: 1)) { error in
        releaseExpectTrue(String(describing: error).contains("rollout_percent"))
    }
}

@Test func shortManifestLifetimeIsRefusedAndExpiringDelegationWarns() throws {
    let root = try releaseTemporaryDirectory("lifetimes")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    releaseExpectThrows(try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: root.appendingPathComponent("beta.json"),
        payloadOutput: nil,
        serial: 1,
        expires: Date().addingTimeInterval(5 * 24 * 60 * 60),
        dryRun: true,
        initialRelease: true
    )) { error in
        releaseExpectTrue(String(describing: error).contains("less than 30 days"))
    }
    let late = try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: root.appendingPathComponent("beta.json"),
        payloadOutput: nil,
        serial: 1,
        dryRun: true,
        now: Date().addingTimeInterval(17 * 30 * 24 * 60 * 60),
        initialRelease: true
    )
    releaseExpectTrue(late.warnings.contains { $0.contains("renew") })
}

@Test func delegationRequiresExplicitVersionAndCarriesRevocations() throws {
    let root = try releaseTemporaryDirectory("delegation-safety")
    defer { try? FileManager.default.removeItem(at: root) }
    let repo = root.appendingPathComponent("repo", isDirectory: true)
    let first = try KeyCeremony.generate(outputDirectory: root.appendingPathComponent("k1", isDirectory: true), repositoryRoot: repo)
    let second = try KeyCeremony.generate(outputDirectory: root.appendingPathComponent("k2", isDirectory: true), repositoryRoot: repo)
    let third = try KeyCeremony.generate(outputDirectory: root.appendingPathComponent("k3", isDirectory: true), repositoryRoot: repo)
    let rootKey = URL(fileURLWithPath: first.rootKeyFiles[0])

    releaseExpectThrows(try KeyCeremony.signDelegation(rootKeyFile: rootKey, releaseKeyFiles: [URL(fileURLWithPath: first.releaseKeyFile)])) { error in
        releaseExpectTrue(String(describing: error).contains("--bump-from"))
    }

    let v1 = root.appendingPathComponent("v1.json")
    _ = try KeyCeremony.signDelegation(rootKeyFile: rootKey, releaseKeyFiles: [URL(fileURLWithPath: first.releaseKeyFile)], version: 1, outputFile: v1)
    let v2 = root.appendingPathComponent("v2.json")
    _ = try KeyCeremony.signDelegation(rootKeyFile: rootKey, releaseKeyFiles: [URL(fileURLWithPath: second.releaseKeyFile)], bumpFrom: v1, revokedKeyIDs: [first.releaseKeyID], outputFile: v2)

    let envelope = root.appendingPathComponent("envelope.json")
    try Data(CanonicalJSON.encode(["delegation": try jsonObject(at: v2), "payload": "e30="])).write(to: envelope)
    let v3 = try KeyCeremony.signDelegation(rootKeyFile: rootKey, releaseKeyFiles: [URL(fileURLWithPath: third.releaseKeyFile)], bumpFrom: envelope)
    releaseExpectEqual(v3.version, 3)
    releaseExpectTrue(v3.revokedKeyIDs.contains(first.releaseKeyID))

    releaseExpectThrows(try KeyCeremony.signDelegation(rootKeyFile: rootKey, releaseKeyFiles: [URL(fileURLWithPath: first.releaseKeyFile)], bumpFrom: v2)) { error in
        releaseExpectTrue(String(describing: error).contains("revoked by the previous delegation"))
    }
}

@Test func keyGenerationNeverOverwritesAndChecksTheOutputRepository() throws {
    let root = try releaseTemporaryDirectory("key-safety")
    defer { try? FileManager.default.removeItem(at: root) }
    let unrelatedRepo = root.appendingPathComponent("unrelated", isDirectory: true)
    let realRepo = root.appendingPathComponent("real", isDirectory: true)
    try FileManager.default.createDirectory(at: realRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    releaseExpectThrows(try KeyCeremony.generate(outputDirectory: realRepo.appendingPathComponent("keys", isDirectory: true), repositoryRoot: unrelatedRepo)) { error in
        releaseExpectTrue(String(describing: error).contains("inside the repository"))
    }

    let output = root.appendingPathComponent("keys", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: output.appendingPathComponent("release.ed25519.json"))
    releaseExpectThrows(try KeyCeremony.generate(outputDirectory: output, repositoryRoot: unrelatedRepo)) { error in
        releaseExpectTrue(String(describing: error).contains("never overwritten"))
    }
    releaseExpectTrue(!FileManager.default.fileExists(atPath: output.appendingPathComponent("root-1.ed25519.json").path))
    let kept = try Data(contentsOf: output.appendingPathComponent("release.ed25519.json"))
    releaseExpectEqual(kept, Data("keep".utf8))

    let fresh = try KeyCeremony.generate(outputDirectory: root.appendingPathComponent("fresh", isDirectory: true), repositoryRoot: unrelatedRepo)
    let freshMode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("fresh").path)[.posixPermissions] as? NSNumber
    releaseExpectEqual(freshMode?.intValue, 0o700)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fresh.releaseKeyFile)
    releaseExpectThrows(try KeyCeremony.readPrivateKey(at: URL(fileURLWithPath: fresh.releaseKeyFile))) { error in
        releaseExpectTrue(String(describing: error).contains("chmod 600"))
    }
}

@Test func rootKeyResolutionRefusesTestAnchorsAndProductionMismatch() throws {
    let a = Data(repeating: 1, count: 32).base64EncodedString()
    let b = Data(repeating: 2, count: 32).base64EncodedString()
    let c = Data(repeating: 3, count: 32).base64EncodedString()
    let unpinned = try RootKeyResolution.resolve([a, b], production: [])
    releaseExpectEqual(unpinned.count, 2)
    releaseExpectThrows(try RootKeyResolution.resolve([a, a], production: []))
    releaseExpectThrows(try RootKeyResolution.resolve(Array(KnownTestAnchors.publicKeys), production: [])) { error in
        releaseExpectTrue(String(describing: error).contains("test-only"))
    }
    let production = try [a, b].map { try Ed25519PublicKey(base64Encoded: $0) }
    let pinned = try RootKeyResolution.resolve([], production: production)
    releaseExpectEqual(pinned.map(\.base64Encoded), [a, b])
    releaseExpectThrows(try RootKeyResolution.resolve([a, c], production: production)) { error in
        releaseExpectTrue(String(describing: error).contains("production trust anchors"))
    }
}

@Test func runtimePackageRefusesHelperWithTestAnchor() throws {
    let root = try releaseTemporaryDirectory("runtime-test-anchor")
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = [Data(repeating: 1, count: 32).base64EncodedString(), Data(repeating: 2, count: 32).base64EncodedString()]
    let payload = try makeFakeRuntimePayload(root: root, rootKeys: keys + [KnownTestAnchors.publicKeys.sorted()[0]], testingMarker: nil)
    releaseExpectThrows(try AssetPackager(signatureVerification: .disabledForTests).packageRuntime(RuntimePackageOptions(
        payload: payload,
        outputDirectory: root.appendingPathComponent("out", isDirectory: true),
        serial: 14,
        version: "1.4.0",
        shellFormats: [2],
        certificateSHA1: String(repeating: "d", count: 40),
        rootPublicKeys: keys,
        checkReleaseBinaryScript: URL(fileURLWithPath: "/Volumes/T9/projects/arc-keepalive-updater/updater/scripts/check-release-binary.sh")
    ))) { error in
        releaseExpectTrue(String(describing: error).contains("test-only root anchor"))
    }
}

@Test func enginePackageRefusesSymlinksTheHelperWouldReject() throws {
    let root = try releaseTemporaryDirectory("engine-symlink")
    defer { try? FileManager.default.removeItem(at: root) }
    let framework = try makeFakeFramework(root: root)
    try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/A/Resources/escape").path, withDestinationPath: "/etc/hosts")
    releaseExpectThrows(try AssetPackager(signatureVerification: .disabledForTests).packageEngine(EnginePackageOptions(
        framework: framework,
        outputDirectory: root.appendingPathComponent("out", isDirectory: true),
        serial: 2_026_112_601,
        name: "159.0.8154.34-r2",
        chromium: "159.0.8154.34",
        architectures: ["arm64"],
        minimumMacOS: "12.0",
        runtimeMinimum: 12,
        shellFormats: [2],
        arcBuilds: [91540],
        sameProfileAs: [],
        certificateSHA1: String(repeating: "c", count: 40)
    ))) { error in
        releaseExpectTrue(String(describing: error).contains("outside the archive"))
    }
}

@Test func enginePackageCLIRequiresCompatibilityCheck() throws {
    releaseExpectThrows(try ArcAliveReleaseToolCLI.run(arguments: [
        "package", "engine", "--framework", "/nonexistent", "--output-dir", "/nonexistent", "--serial", "1",
        "--name", "n", "--chromium", "1.2.3.4", "--min-macos", "12.0", "--runtime-min", "1",
        "--cert-sha1", String(repeating: "c", count: 40)
    ])) { error in
        releaseExpectTrue(String(describing: error).contains("--arc-binary"))
    }
}

@Test func publishPlanVerifiesSignatureNotesAndAssets() throws {
    let root = try releaseTemporaryDirectory("publish-safety")
    defer { try? FileManager.default.removeItem(at: root) }
    let asset = root.appendingPathComponent("engine-2026112601.zip")
    try Data("engine bytes".utf8).write(to: asset)
    let fixture = try makeManifestFixture(root: root, engineAsset: asset)
    let envelope = root.appendingPathComponent("beta.json")
    _ = try signInitial(fixture, output: envelope, serial: 600)
    func plan(envelope: URL = envelope, notes: URL = fixture.notesFile, assets: [URL] = [asset]) throws -> PublishPlanResult {
        try PublishPlanning.plan(envelope: envelope, payload: nil, notesHTML: notes, assets: assets, rootPublicKeys: fixture.rootPublicKeys, outputDirectory: nil, dryRun: true)
    }
    _ = try plan()

    let otherNotes = root.appendingPathComponent("other.html")
    try Data("<p>Different</p>".utf8).write(to: otherNotes)
    releaseExpectThrows(try plan(notes: otherNotes)) { error in
        releaseExpectTrue(String(describing: error).contains("differ from release.notes_html"))
    }

    let stray = root.appendingPathComponent("engine-old.zip")
    try Data("old engine bytes".utf8).write(to: stray)
    releaseExpectThrows(try plan(assets: [stray])) { error in
        releaseExpectTrue(String(describing: error).contains("does not match any asset"))
    }
    let renamed = root.appendingPathComponent("renamed.zip")
    try FileManager.default.copyItem(at: asset, to: renamed)
    releaseExpectThrows(try plan(assets: [renamed])) { error in
        releaseExpectTrue(String(describing: error).contains("file name"))
    }

    var object = try jsonObject(at: envelope)
    var payload = try ReleaseJSON.object(from: try releaseRequire(Data(base64Encoded: try releaseRequire(object["payload"] as? String))), label: "payload")
    payload["holds"] = [2_026_112_601]
    object["payload"] = try CanonicalJSON.encode(payload).base64EncodedString()
    let tampered = root.appendingPathComponent("tampered.json")
    try CanonicalJSON.encode(object).write(to: tampered)
    releaseExpectThrows(try plan(envelope: tampered))
}

@Test func markdownCodeSpansAndLinksAreNotReinterpreted() throws {
    let html = try ReleaseNotesRendering.renderMarkdown("""
    - `a*b*c` and `[x](https://example.com)`
    - *see [the **notes**](https://example.com/a*b*c) now*
    """)
    releaseExpectTrue(html.contains("<code>a*b*c</code>"), html)
    releaseExpectTrue(html.contains("<code>[x](https://example.com)</code>"), html)
    releaseExpectTrue(html.contains("<em>see <a href=\"https://example.com/a*b*c\">the <strong>notes</strong></a> now</em>"), html)
    _ = try ReleaseNotesHTML(validating: html)
    let plain = try ReleaseNotesRendering.renderMarkdown("[x](http://example.com) [y](javascript:alert(1)) <script>")
    releaseExpectTrue(!plain.contains("<a ") && !plain.contains("<script"), plain)
    _ = try ReleaseNotesHTML(validating: plain)
}
