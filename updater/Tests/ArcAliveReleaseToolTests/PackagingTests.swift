import Foundation
import Testing
import ArcAliveUpdateCore
import ArcAliveUpdater
@testable import ArcAliveReleaseTool

@Test func enginePackageUsesWrapperZipAndWritesManifestMetadata() throws {
    let root = try releaseTemporaryDirectory("engine-package")
    defer { try? FileManager.default.removeItem(at: root) }
    let framework = try makeFakeFramework(root: root)
    let output = root.appendingPathComponent("out", isDirectory: true)
    let script = root.appendingPathComponent("check-engine.sh")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let arcBinary = root.appendingPathComponent("Arc")
    try Data("fake arc".utf8).write(to: arcBinary)

    let packager = AssetPackager(signatureVerification: .disabledForTests)
    let result = try packager.packageEngine(EnginePackageOptions(
        framework: framework,
        outputDirectory: output,
        serial: 2_026_112_601,
        name: "159.0.8154.34-r2",
        chromium: "159.0.8154.34",
        architectures: ["arm64"],
        minimumMacOS: "12.0",
        runtimeMinimum: 12,
        shellFormats: [2],
        arcBuilds: [91540],
        sameProfileAs: [2_026_111_901],
        certificateSHA1: String(repeating: "c", count: 40),
        checkEngineScript: script,
        arcBinaries: [arcBinary]
    ))

    let actualZipSize = try ReleaseFileUtilities.fileSize(at: URL(fileURLWithPath: result.zipFile))
    let actualZipSHA = try ReleaseFileUtilities.sha256File(at: URL(fileURLWithPath: result.zipFile))
    releaseExpectEqual(result.size, actualZipSize)
    releaseExpectEqual(result.sha256, actualZipSHA)
    releaseExpectEqual(result.checks, [arcBinary.path])
    let metadata = try jsonObject(at: URL(fileURLWithPath: result.metadataFile))
    releaseExpectEqual((metadata["serial"] as? NSNumber)?.uint64Value, 2_026_112_601)
    let asset = try releaseRequire(metadata["asset"] as? [String: Any])
    releaseExpectEqual(asset["sha256"] as? String, result.sha256)
    releaseExpectEqual(asset["tree_sha256"] as? String, result.treeSHA256)

    let extracted = root.appendingPathComponent("extracted", isDirectory: true)
    try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
    _ = try ReleaseProcessRunner.requireSuccess(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-x", "-k", "--noqtn", "--noacl", result.zipFile, extracted.path])
    let entries = try FileManager.default.contentsOfDirectory(atPath: extracted.path)
    releaseExpectEqual(entries, ["ArcCore.framework"])
    let extractedFramework = extracted.appendingPathComponent("ArcCore.framework", isDirectory: true)
    let extractedTreeHash = try FrameworkTreeHash.hash(rootAt: extractedFramework)
    releaseExpectEqual(extractedTreeHash, result.treeSHA256)
    releaseExpectTrue(FileManager.default.fileExists(atPath: extractedFramework.appendingPathComponent("Versions/A/Resources/Info.plist").path))
    for licenseFile in ArtifactVerifier.requiredEngineLicenseFiles {
        releaseExpectTrue(FileManager.default.fileExists(atPath: extractedFramework.appendingPathComponent(licenseFile).path))
    }

    let secondOutput = root.appendingPathComponent("out-second", isDirectory: true)
    let second = try packager.packageEngine(EnginePackageOptions(
        framework: framework,
        outputDirectory: secondOutput,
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
    ))
    releaseExpectEqual(second.sha256, result.sha256)
}

@Test func enginePackageRefusesFrameworksWithoutExternalFrameworkCapability() throws {
    let root = try releaseTemporaryDirectory("engine-capability")
    defer { try? FileManager.default.removeItem(at: root) }
    let framework = try makeFakeFramework(root: root)
    try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(to: framework.appendingPathComponent("Versions/A/Resources/Info.plist"))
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
        releaseExpectTrue(String(describing: error).contains("ArcAliveExternalFramework"))
    }
}

@Test func enginePackageRefusesFrameworksWithoutRequiredLicenseFiles() throws {
    let root = try releaseTemporaryDirectory("engine-licenses")
    defer { try? FileManager.default.removeItem(at: root) }
    let framework = try makeFakeFramework(root: root)
    try FileManager.default.removeItem(at: framework.appendingPathComponent("Versions/A/Resources/licenses/LICENSE.chromium"))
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
        releaseExpectTrue(String(describing: error).contains("LICENSE.chromium"))
    }
}

@Test func runtimePackageWritesRootZipAndRejectsTestingHelpers() throws {
    let root = try releaseTemporaryDirectory("runtime-package")
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = [Data(repeating: 1, count: 32).base64EncodedString(), Data(repeating: 2, count: 32).base64EncodedString()]
    let payload = try makeFakeRuntimePayload(root: root, rootKeys: keys, testingMarker: nil)
    let checkScript = checkReleaseBinaryScriptURL()
    let output = root.appendingPathComponent("out", isDirectory: true)

    let packager = AssetPackager(signatureVerification: .disabledForTests)
    let result = try packager.packageRuntime(RuntimePackageOptions(
        payload: payload,
        outputDirectory: output,
        serial: 14,
        version: "1.4.0",
        shellFormats: [2],
        certificateSHA1: String(repeating: "d", count: 40),
        rootPublicKeys: keys,
        checkReleaseBinaryScript: checkScript
    ))
    let metadata = try jsonObject(at: URL(fileURLWithPath: result.metadataFile))
    releaseExpectEqual((metadata["serial"] as? NSNumber)?.uint64Value, 14)
    releaseExpectEqual(metadata["version"] as? String, "1.4.0")

    let extracted = root.appendingPathComponent("extracted-runtime", isDirectory: true)
    try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
    _ = try ReleaseProcessRunner.requireSuccess(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-x", "-k", "--noqtn", "--noacl", result.zipFile, extracted.path])
    releaseExpectTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("ArcKeepAlive.dylib").path))
    releaseExpectTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("bin/arc-alive-update").path))
    releaseExpectTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("runtime.json").path))
    let extractedRuntimeTreeHash = try FrameworkTreeHash.hash(rootAt: extracted)
    releaseExpectEqual(extractedRuntimeTreeHash, result.treeSHA256)

    let badPayload = try makeFakeRuntimePayload(root: root.appendingPathComponent("bad", isDirectory: true), rootKeys: keys, testingMarker: "--test-skip-signature-verification")
    releaseExpectThrows(try packager.packageRuntime(RuntimePackageOptions(
        payload: badPayload,
        outputDirectory: root.appendingPathComponent("bad-out", isDirectory: true),
        serial: 14,
        version: "1.4.0",
        shellFormats: [2],
        certificateSHA1: String(repeating: "d", count: 40),
        rootPublicKeys: keys,
        checkReleaseBinaryScript: checkScript
    ))) { error in
        releaseExpectTrue(String(describing: error).contains("test-build controls"))
    }
}

@Test func runtimePackageRejectsTestingDylibsAndAnotherStoreRoot() throws {
    let root = try releaseTemporaryDirectory("runtime-dylib-root")
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = [Data(repeating: 1, count: 32).base64EncodedString(), Data(repeating: 2, count: 32).base64EncodedString()]
    let checkScript = checkReleaseBinaryScriptURL()
    func package(_ payload: URL, _ name: String) throws {
        _ = try AssetPackager(signatureVerification: .disabledForTests).packageRuntime(RuntimePackageOptions(
            payload: payload,
            outputDirectory: root.appendingPathComponent(name, isDirectory: true),
            serial: 14,
            version: "1.4.0",
            shellFormats: [2],
            certificateSHA1: String(repeating: "d", count: 40),
            rootPublicKeys: keys,
            checkReleaseBinaryScript: checkScript
        ))
    }

    let testingDylib = try makeFakeRuntimePayload(root: root.appendingPathComponent("testing", isDirectory: true), rootKeys: keys, testingMarker: nil)
    let dylib = testingDylib.appendingPathComponent("ArcKeepAlive.dylib")
    try Data((try String(contentsOf: dylib, encoding: .utf8) + "ARC_ALIVE_UPDATE_TEST_ROOT_KEYS\n").utf8).write(to: dylib)
    releaseExpectThrows(try package(testingDylib, "testing-out")) { error in
        releaseExpectTrue(String(describing: error).contains("test-build controls"))
    }

    let otherRoot = try makeFakeRuntimePayload(root: root.appendingPathComponent("other", isDirectory: true), rootKeys: keys, testingMarker: nil)
    try Data("/Users/Shared/Somewhere Else\n".utf8).write(to: otherRoot.appendingPathComponent("store-root.txt"))
    releaseExpectThrows(try package(otherRoot, "other-out")) { error in
        releaseExpectTrue(String(describing: error).contains("store-root.txt"))
    }

    let staleBinary = try makeFakeRuntimePayload(root: root.appendingPathComponent("stale", isDirectory: true), rootKeys: keys, testingMarker: nil)
    try Data("fake dylib\n/Users/Shared/Old Root\n".utf8).write(to: staleBinary.appendingPathComponent("ArcKeepAlive.dylib"))
    releaseExpectThrows(try package(staleBinary, "stale-out")) { error in
        releaseExpectTrue(String(describing: error).contains("was not built for store root"))
    }
}

@Test func runtimePackageRefusesIncompletePayloads() throws {
    let root = try releaseTemporaryDirectory("runtime-incomplete")
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = [Data(repeating: 1, count: 32).base64EncodedString(), Data(repeating: 2, count: 32).base64EncodedString()]
    let payload = try makeFakeRuntimePayload(root: root, rootKeys: keys, testingMarker: nil)
    try FileManager.default.removeItem(at: payload.appendingPathComponent("pinned-release.txt"))
    try FileManager.default.removeItem(at: payload.appendingPathComponent("bin/keychain-grant"))
    releaseExpectThrows(try AssetPackager(signatureVerification: .disabledForTests).packageRuntime(RuntimePackageOptions(
        payload: payload,
        outputDirectory: root.appendingPathComponent("out", isDirectory: true),
        serial: 14,
        version: "1.4.0",
        shellFormats: [2],
        certificateSHA1: String(repeating: "d", count: 40),
        rootPublicKeys: keys,
        checkReleaseBinaryScript: checkReleaseBinaryScriptURL()
    ))) { error in
        releaseExpectTrue(String(describing: error).contains("pinned-release.txt"))
    }
}

@Test func runtimePackageRefusesMissingProductionAnchors() throws {
    let root = try releaseTemporaryDirectory("runtime-anchors")
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = [Data(repeating: 1, count: 32).base64EncodedString(), Data(repeating: 2, count: 32).base64EncodedString()]
    let payload = try makeFakeRuntimePayload(root: root, rootKeys: [keys[0]], testingMarker: nil)
    let checkScript = checkReleaseBinaryScriptURL()
    releaseExpectThrows(try AssetPackager(signatureVerification: .disabledForTests).packageRuntime(RuntimePackageOptions(
        payload: payload,
        outputDirectory: root.appendingPathComponent("out", isDirectory: true),
        serial: 14,
        version: "1.4.0",
        shellFormats: [2],
        certificateSHA1: String(repeating: "d", count: 40),
        rootPublicKeys: keys,
        checkReleaseBinaryScript: checkScript
    ))) { error in
        releaseExpectTrue(String(describing: error).contains("production root anchors"))
    }
}

func makeFakeFramework(root: URL) throws -> URL {
    let framework = root.appendingPathComponent("ArcCore.framework", isDirectory: true)
    let version = framework.appendingPathComponent("Versions/A", isDirectory: true)
    try FileManager.default.createDirectory(at: version.appendingPathComponent("Resources"), withIntermediateDirectories: true)
    try Data("fake engine\n".utf8).write(to: version.appendingPathComponent("ArcCore"))
    try """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>ArcAliveExternalFramework</key><true/>
    </dict></plist>
    """.write(to: version.appendingPathComponent("Resources/Info.plist"), atomically: true, encoding: .utf8)
    let licenses = version.appendingPathComponent("Resources/licenses", isDirectory: true)
    try FileManager.default.createDirectory(at: licenses, withIntermediateDirectories: true)
    for (name, text) in [
        ("LICENSE", "engine license\n"),
        ("NOTICE", "engine notice\n"),
        ("LICENSE.chromium", "chromium license\n"),
        ("about_credits.html", "<html><body>generated credits</body></html>\n")
    ] {
        try Data(text.utf8).write(to: licenses.appendingPathComponent(name))
    }
    try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
    try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("ArcCore").path, withDestinationPath: "Versions/Current/ArcCore")
    try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
    return framework
}

func makeFakeRuntimePayload(root: URL, rootKeys: [String], testingMarker: String?) throws -> URL {
    let payload = root.appendingPathComponent("payload", isDirectory: true)
    try FileManager.default.createDirectory(at: payload.appendingPathComponent("bin"), withIntermediateDirectories: true)
    try Data("fake dylib\n\(StoreLocation.root)\n".utf8).write(to: payload.appendingPathComponent("ArcKeepAlive.dylib"))
    var helper = "fake helper\n\(StoreLocation.root)\n" + rootKeys.joined(separator: "\n") + "\n"
    if let testingMarker {
        helper += testingMarker + "\n"
    }
    try Data(helper.utf8).write(to: payload.appendingPathComponent("bin/arc-alive-update"))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: payload.appendingPathComponent("bin/arc-alive-update").path)
    for file in ["apply.sh", "check-engine.sh", "signing-identity.sh"] {
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: payload.appendingPathComponent(file))
    }
    for file in ["config.default.json", "known-releases.txt", "pinned-release.txt"] {
        try Data("{}\n".utf8).write(to: payload.appendingPathComponent(file))
    }
    try FileManager.default.createDirectory(at: payload.appendingPathComponent("licenses"), withIntermediateDirectories: true)
    try Data("license\n".utf8).write(to: payload.appendingPathComponent("licenses/SQLCipher-LICENSE.md"))
    for tool in ["inject", "macho-scan", "keychain-grant", "app-swap", "arc-alive-import"] {
        let path = payload.appendingPathComponent("bin/\(tool)")
        try Data("tool\n".utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    }
    try Data("\(StoreLocation.root)\n".utf8).write(to: payload.appendingPathComponent("store-root.txt"))
    return payload
}
