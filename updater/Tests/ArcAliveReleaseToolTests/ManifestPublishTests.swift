import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveReleaseTool

@Test func manifestUpdateSignsVerifiesAndProtectsSerialsAndBuilds() throws {
    let root = try releaseTemporaryDirectory("manifest-update")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    let envelope = root.appendingPathComponent("stable.json")
    let result = try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: envelope,
        payloadOutput: nil,
        serial: 100,
        dryRun: false,
        now: Date(),
        initialRelease: true
    )
    releaseExpectEqual(result.serial, 100)
    releaseExpectEqual(result.channel, "beta")
    releaseExpectEqual(result.releaseID, "2026.48.1")
    releaseExpectTrue(FileManager.default.fileExists(atPath: envelope.path))
    let payloadOut = root.appendingPathComponent("stable.payload.json")
    releaseExpectTrue(FileManager.default.fileExists(atPath: payloadOut.path))

    let envelopeObject = try jsonObject(at: envelope)
    let payloadText = try releaseRequire(envelopeObject["payload"] as? String)
    let embeddedPayload = try releaseRequire(Data(base64Encoded: payloadText))
    let payloadFileData = try Data(contentsOf: payloadOut)
    releaseExpectEqual(payloadFileData, embeddedPayload)
    let signedPayload = try ReleaseJSON.object(from: embeddedPayload, label: "signed payload")
    releaseExpectEqual((signedPayload["serial"] as? NSNumber)?.uint64Value, 100)
    let release = try releaseRequire(signedPayload["release"] as? [String: Any])
    releaseExpectEqual(release["rollout_percent"] as? Int, 35)
    releaseExpectEqual((release["build"] as? NSNumber)?.uint64Value, 100_001)
    releaseExpectEqual(release["notes_html"] as? String, "<p>Hello <strong>update</strong></p>")

    releaseExpectThrows(try ManifestAuthoring.propose(ManifestProposeOptions(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: envelope,
        serial: 100,
        issued: Date(),
        output: nil,
        dryRun: true
    ))) { error in
        releaseExpectTrue(String(describing: error).contains("reuse or decrease"))
    }

    releaseExpectThrows(try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: envelope,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: root.appendingPathComponent("next.json"),
        payloadOutput: nil,
        serial: nil,
        dryRun: true,
        now: Date()
    )) { error in
        releaseExpectTrue(String(describing: error).contains("release build"))
    }
}

@Test func releaseBuildIsDerivedFromTheReleaseSequence() throws {
    let fromSequence = try ManifestAuthoring.releaseBuild(["sequence": 3])
    let matching = try ManifestAuthoring.releaseBuild(["sequence": 3, "build": 100_003])
    let explicit = try ManifestAuthoring.releaseBuild(["build": 100_004])
    releaseExpectEqual(fromSequence, 100_003)
    releaseExpectEqual(matching, 100_003)
    releaseExpectEqual(explicit, 100_004)
    let refused: [[String: Any]] = [[:], ["sequence": 0], ["sequence": 100_000], ["sequence": 3, "build": 100_004], ["build": 2_026_112_601], ["build": 91_541]]
    for release in refused {
        releaseExpectThrows(try ManifestAuthoring.releaseBuild(release))
    }
}

@Test func manifestHoldAndPromoteRewriteOnlyOperationalFieldsAndResign() throws {
    let root = try releaseTemporaryDirectory("manifest-hold")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    let first = root.appendingPathComponent("beta.json")
    _ = try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: first,
        payloadOutput: nil,
        serial: 200,
        dryRun: false,
        now: Date(),
        initialRelease: true
    )
    let second = root.appendingPathComponent("beta-held.json")
    let result = try ManifestAuthoring.mutate(
        existingEnvelope: first,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: second,
        payloadOutput: nil,
        rolloutPercent: 10,
        holdSerials: [fixture.engineSerial],
        channel: nil,
        serial: 201,
        dryRun: false,
        now: Date()
    )
    releaseExpectEqual(result.serial, 201)
    let envelopeObject = try jsonObject(at: second)
    let payloadData = try releaseRequire(Data(base64Encoded: try releaseRequire(envelopeObject["payload"] as? String)))
    let payload = try ReleaseJSON.object(from: payloadData, label: "held payload")
    releaseExpectEqual((payload["holds"] as? [NSNumber])?.map(\.uint64Value), [fixture.engineSerial])
    let release = try releaseRequire(payload["release"] as? [String: Any])
    releaseExpectEqual(release["rollout_percent"] as? Int, 10)
}

@Test func manifestUpdateCarriesForwardHoldsAndRollbackUnlessExplicitlyRemoved() throws {
    let root = try releaseTemporaryDirectory("manifest-carry-forward")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    let first = root.appendingPathComponent("carry-first.json")
    _ = try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: first,
        payloadOutput: nil,
        serial: 500,
        dryRun: false,
        now: Date(),
        initialRelease: true
    )
    let held = root.appendingPathComponent("carry-held.json")
    _ = try ManifestAuthoring.mutate(
        existingEnvelope: first,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: held,
        payloadOutput: nil,
        rolloutPercent: nil,
        holdSerials: [fixture.engineSerial, 999],
        channel: nil,
        serial: 501,
        dryRun: false,
        now: Date()
    )
    let object = try jsonObject(at: fixture.descriptionFile)
    var rewritten = object
    var release = try releaseRequire(rewritten["release"] as? [String: Any])
    release["sequence"] = 2
    rewritten["release"] = release
    rewritten.removeValue(forKey: "holds")
    rewritten.removeValue(forKey: "rollback")
    let description = root.appendingPathComponent("carry-description.json")
    try JSONSerialization.data(withJSONObject: rewritten, options: [.sortedKeys]).write(to: description)
    let second = root.appendingPathComponent("carry-second.json")
    func update() throws -> ManifestSignResult {
        try ManifestAuthoring.update(
            descriptionFile: description,
            existingEnvelope: held,
            delegationFile: fixture.delegationFile,
            releaseKeyFile: fixture.releaseKeyFile,
            rootPublicKeys: fixture.rootPublicKeys,
            output: second,
            payloadOutput: nil,
            serial: nil,
            dryRun: true,
            now: Date()
        )
    }
    releaseExpectThrows(try update()) { error in
        releaseExpectTrue(String(describing: error).contains("published hold \(fixture.engineSerial) is carried forward"))
    }

    rewritten["holds"] = [fixture.engineSerial]
    try JSONSerialization.data(withJSONObject: rewritten, options: [.sortedKeys]).write(to: description)
    let result = try update()
    releaseExpectEqual(result.holds, [999, fixture.engineSerial])
    rewritten.removeValue(forKey: "holds")
    releaseExpectEqual(result.rolloutPercent, 35)
    releaseExpectEqual(result.delegationVersion, 1)

    rewritten["remove_holds"] = [fixture.engineSerial]
    rewritten["rollback"] = NSNull()
    try JSONSerialization.data(withJSONObject: rewritten, options: [.sortedKeys]).write(to: description)
    let removed = try ManifestAuthoring.update(
        descriptionFile: description,
        existingEnvelope: held,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: second,
        payloadOutput: nil,
        serial: nil,
        dryRun: true,
        now: Date()
    )
    releaseExpectEqual(removed.holds, [999])
}

@Test func publishPlanWritesPagesLayoutAndDryRunWritesNothing() throws {
    let root = try releaseTemporaryDirectory("publish-plan")
    defer { try? FileManager.default.removeItem(at: root) }
    let asset = root.appendingPathComponent("engine-2026112601.zip")
    try Data("not a real zip, only a publish plan fixture".utf8).write(to: asset)
    let fixture = try makeManifestFixture(root: root, engineAsset: asset)
    let envelope = root.appendingPathComponent("beta.json")
    _ = try ManifestAuthoring.update(
        descriptionFile: fixture.descriptionFile,
        existingEnvelope: nil,
        delegationFile: fixture.delegationFile,
        releaseKeyFile: fixture.releaseKeyFile,
        rootPublicKeys: fixture.rootPublicKeys,
        output: envelope,
        payloadOutput: nil,
        serial: 300,
        dryRun: false,
        now: Date(),
        initialRelease: true
    )
    let pages = root.appendingPathComponent("pages", isDirectory: true)
    let plan = try PublishPlanning.plan(
        envelope: envelope,
        payload: root.appendingPathComponent("beta.payload.json"),
        notesHTML: fixture.notesFile,
        assets: [asset],
        rootPublicKeys: fixture.rootPublicKeys,
        outputDirectory: pages,
        dryRun: false
    )
    releaseExpectEqual(plan.githubAssets, [asset.lastPathComponent])
    releaseExpectEqual(plan.pagesFiles, [
        "docs/update/v1/beta.json",
        "docs/update/v1/beta.payload.json",
        "docs/release-notes/2026.48.1.html"
    ])
    releaseExpectEqual(plan.assumedPublishedURLs, ["https://github.com/AdamEXu/arc-alive/releases/download/runtime-14/runtime-14.zip"])
    releaseExpectTrue(FileManager.default.fileExists(atPath: pages.appendingPathComponent("docs/update/v1/beta.json").path))
    releaseExpectTrue(FileManager.default.fileExists(atPath: pages.appendingPathComponent("docs/update/v1/beta.payload.json").path))
    releaseExpectTrue(FileManager.default.fileExists(atPath: pages.appendingPathComponent("docs/release-notes/2026.48.1.html").path))

    let dryPages = root.appendingPathComponent("dry-pages", isDirectory: true)
    let dryPlan = try PublishPlanning.plan(
        envelope: envelope,
        payload: nil,
        notesHTML: fixture.notesFile,
        assets: [asset],
        rootPublicKeys: fixture.rootPublicKeys,
        outputDirectory: dryPages,
        dryRun: true
    )
    releaseExpectTrue(dryPlan.dryRun)
    releaseExpectTrue(!FileManager.default.fileExists(atPath: dryPages.appendingPathComponent("docs/update/v1/beta.json").path))
}

@Test func manifestAndPublishCLIReturnJSON() throws {
    let root = try releaseTemporaryDirectory("manifest-cli")
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = try makeManifestFixture(root: root)
    let output = root.appendingPathComponent("cli.json")
    let text = try ArcAliveReleaseToolCLI.run(arguments: [
        "manifest", "update",
        "--description", fixture.descriptionFile.path,
        "--delegation", fixture.delegationFile.path,
        "--release-key", fixture.releaseKeyFile.path,
        "--root-public-key", fixture.rootPublicKeys[0],
        "--root-public-key", fixture.rootPublicKeys[1],
        "--output", output.path,
        "--serial", "400",
        "--initial",
        "--dry-run"
    ])
    let object = try releaseRequire(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    releaseExpectEqual(object["ok"] as? Bool, true)
    releaseExpectEqual((object["serial"] as? NSNumber)?.uint64Value, 400)
    releaseExpectEqual(object["dry_run"] as? Bool, true)
    releaseExpectTrue(!FileManager.default.fileExists(atPath: output.path))
}


@Test func markdownNotesRenderIntoValidatedHTMLAndManifest() throws {
    let root = try releaseTemporaryDirectory("markdown-notes")
    defer { try? FileManager.default.removeItem(at: root) }
    let markdown = root.appendingPathComponent("notes.md")
    try Data("""
    # Arc Alive 2026.48.1

    - Chromium **159.0.8154.34**
    - Fixes `update` recovery
    - [Details](https://arc.axu.dev/release-notes/2026.48.1.html)
    """.utf8).write(to: markdown)
    let output = root.appendingPathComponent("notes.html")
    let result = try PublishPlanning.renderNotes(input: markdown, output: output, releaseID: "2026.48.1", dryRun: false)
    releaseExpectEqual(result.releaseID, "2026.48.1")
    let html = String(decoding: try Data(contentsOf: output), as: UTF8.self)
    releaseExpectTrue(html.contains("<h1>Arc Alive 2026.48.1</h1>"))
    releaseExpectTrue(html.contains("<strong>159.0.8154.34</strong>"))
    releaseExpectTrue(html.contains("<code>update</code>"))
    releaseExpectTrue(html.contains("href=\"https://arc.axu.dev/release-notes/2026.48.1.html\""))
    releaseExpectTrue(html.contains("<meta charset=\"utf-8\">"))
    releaseExpectTrue(html.contains("<title>Arc Alive 2026.48.1</title>"))
    _ = try ReleaseNotesHTML(validating: try PublishPlanningReleaseNotesFragmentForTest(output))
}

struct ManifestFixture {
    var descriptionFile: URL
    var notesFile: URL
    var delegationFile: URL
    var releaseKeyFile: URL
    var rootPublicKeys: [String]
    var engineSerial: UInt64
    var runtimeSerial: UInt64
}

func makeManifestFixture(root: URL, engineAsset: URL? = nil) throws -> ManifestFixture {
    let repository = root.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let generated = try KeyCeremony.generate(outputDirectory: root.appendingPathComponent("keys", isDirectory: true), repositoryRoot: repository)
    let releaseKeyFile = URL(fileURLWithPath: generated.releaseKeyFile)
    let delegationFile = root.appendingPathComponent("delegation.json")
    _ = try KeyCeremony.signDelegation(
        rootKeyFile: URL(fileURLWithPath: generated.rootKeyFiles[0]),
        releaseKeyFiles: [releaseKeyFile],
        version: 1,
        lifetimeMonths: 18,
        outputFile: delegationFile
    )
    let notesFile = root.appendingPathComponent("notes.html")
    try Data("<p>Hello <strong>update</strong></p>".utf8).write(to: notesFile)
    let engineSerial: UInt64 = 2_026_112_601
    let runtimeSerial: UInt64 = 14
    let engineMetadata = root.appendingPathComponent("engine.json")
    let runtimeMetadata = root.appendingPathComponent("runtime.json")
    var engineObject = engineMetadataObject(serial: engineSerial)
    if let engineAsset {
        var asset = assetObject()
        asset["sha256"] = try ReleaseFileUtilities.sha256File(at: engineAsset)
        asset["size"] = try ReleaseFileUtilities.fileSize(at: engineAsset)
        engineObject["asset"] = asset
    }
    try writeJSONObject(engineObject, to: engineMetadata)
    try writeJSONObject(runtimeMetadataObject(serial: runtimeSerial), to: runtimeMetadata)
    let description: [String: Any] = [
        "channel": "beta",
        "release": [
            "id": "2026.48.1",
            "sequence": 1,
            "title": "Arc Alive 2026.48.1",
            "notes_html_file": notesFile.path,
            "notes_url": "https://arc.axu.dev/release-notes/2026.48.1.html",
            "engine": engineSerial,
            "runtime": runtimeSerial,
            "rollout_percent": 35,
            "critical": false
        ],
        "engine_assets": [[
            "metadata": engineMetadata.path,
            "urls": ["https://github.com/AdamEXu/arc-alive/releases/download/engine-2026112601/engine-2026112601.zip"]
        ]],
        "runtime_assets": [[
            "metadata": runtimeMetadata.path,
            "urls": ["https://github.com/AdamEXu/arc-alive/releases/download/runtime-14/runtime-14.zip"]
        ]],
        "holds": [],
        "rollback": NSNull()
    ]
    let descriptionFile = root.appendingPathComponent("release-description.json")
    try writeJSONObject(description, to: descriptionFile)
    return ManifestFixture(
        descriptionFile: descriptionFile,
        notesFile: notesFile,
        delegationFile: delegationFile,
        releaseKeyFile: releaseKeyFile,
        rootPublicKeys: generated.rootPublicKeys,
        engineSerial: engineSerial,
        runtimeSerial: runtimeSerial
    )
}

func engineMetadataObject(serial: UInt64) -> [String: Any] {
    [
        "serial": serial,
        "name": "159.0.8154.34-r2",
        "chromium": "159.0.8154.34",
        "arch": ["arm64"],
        "min_macos": "12.0",
        "requires": [
            "runtime_min": 12,
            "shell_formats": [2],
            "arc_builds": [91540]
        ],
        "same_profile_as": [],
        "asset": assetObject()
    ]
}

func runtimeMetadataObject(serial: UInt64) -> [String: Any] {
    [
        "serial": serial,
        "version": "1.4.0",
        "requires": ["shell_formats": [2]],
        "asset": assetObject()
    ]
}

func assetObject() -> [String: Any] {
    [
        "format": "zip",
        "size": 123,
        "sha256": String(repeating: "a", count: 64),
        "unpacked_size": 456,
        "tree_sha256": String(repeating: "b", count: 64),
        "signer": [
            "kind": "self-signed",
            "cert_sha1": String(repeating: "c", count: 40)
        ]
    ]
}

func writeJSONObject(_ object: [String: Any], to url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    try data.write(to: url)
}

func PublishPlanningReleaseNotesFragmentForTest(_ output: URL) throws -> String {
    try ReleaseNotesRendering.fragmentFromNotesFile(output)
}
