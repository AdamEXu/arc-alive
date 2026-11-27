import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

@Suite(.serialized) struct StoreInstallerTests {
    @Test
    func initialInstallCreatesHardenedStoreAndFirstGeneration() async throws {
        let root = try makeTempDirectory("install")
        let serverRoot = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        let keys = try UpdaterTestKeys.load()
        let engine = try FixtureFactory.createEngineFixture(in: root)
        let engineAsset = try FixtureFactory.packageEngine(fixture: engine, into: serverRoot)
        let runtimeAsset = try FixtureFactory.createRuntimeAsset(into: serverRoot, certificateSHA1: engine.certificateSHA1)
        let runtimePayload = serverRoot.appendingPathComponent("runtime-payload", isDirectory: true)
        let engineAssetJSON = ManifestFactory.asset(
            urls: [engineAsset.zipFile.absoluteURL.absoluteString],
            size: engineAsset.size,
            sha256: engineAsset.sha256,
            unpackedSize: engineAsset.unpackedSize,
            treeSHA256: engineAsset.treeSHA256,
            certificateSHA1: engineAsset.certificateSHA1
        )
        let runtimeAssetJSON = ManifestFactory.asset(
            urls: ["https://example.invalid/runtime.zip"],
            size: runtimeAsset.size,
            sha256: runtimeAsset.sha256,
            unpackedSize: runtimeAsset.unpackedSize,
            treeSHA256: runtimeAsset.treeSHA256,
            certificateSHA1: runtimeAsset.certificateSHA1
        )
        let manifest = ManifestFactory.manifest(
            serial: 2_026_112_602,
            engineSerial: 2_026_112_601,
            runtimeSerial: 14,
            engines: [ManifestFactory.engine(serial: 2_026_112_601, chromium: "159.0.8154.34", asset: engineAssetJSON)],
            runtimes: [ManifestFactory.runtime(serial: 14, asset: runtimeAssetJSON)]
        )
        let seed = root.appendingPathComponent("seed.json")
        try ManifestFactory.signedEnvelope(keys: keys, manifest: manifest).write(to: seed)

        let tools = VerificationTools(
            checkEngineScript: engine.checkEngineScript,
            arcBinary: engine.arcBinary,
            verifyCodeSignatures: engine.isCodeSigned,
            verifyEngineCompatibility: true,
            performDLCheck: true,
            engineLoadCheckHelper: testUpdaterExecutable()
        )
        var http = HTTPClientOptions(allowInsecureLocalhost: true)
        http.requestTimeout = 5
        http.resourceTimeout = 30
        let store = root.appendingPathComponent("Store", isDirectory: true)
        let installer = StoreInstaller(
            storeRoot: store,
            options: InstallOptions(
                runtimePayload: runtimePayload,
                seedManifest: seed,
                arcBuild: 91_540,
                rootKeys: keys.rootAnchors,
                http: http,
                verificationTools: tools
            )
        )
        let result = try await installer.install()
        requireEqual(result.result, "installed")
        requireEqual(result.generation, 1)
        requireEqual(result.engineSerial, 2_026_112_601)
        requireEqual(result.runtimeSerial, 14)

        let layout = StoreLayout(root: store)
        try StoreValidator.validate(layout: layout, uid: getuid())
        let activeTarget = try FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
        let engineTarget = try FileManager.default.destinationOfSymbolicLink(atPath: layout.generationDirectory(1).appendingPathComponent("ArcCore.framework").path)
        let runtimeTarget = try FileManager.default.destinationOfSymbolicLink(atPath: layout.generationDirectory(1).appendingPathComponent("Runtime").path)
        requireEqual(activeTarget, "Generations/1")
        requireEqual(engineTarget, "../../Engines.noindex/2026112601/ArcCore.framework")
        requireEqual(runtimeTarget, "../../Runtimes/14")
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).appendingPathComponent("ArcCore.framework/Versions/A/ArcCore").path))
        requireTrue(FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: 14).appendingPathComponent("bin/arc-alive-update").path))
        requireTrue(FileManager.default.fileExists(atPath: layout.storeFile.path))
        requireTrue(FileManager.default.fileExists(atPath: layout.runLockFile.path))
        requireTrue(FileManager.default.fileExists(atPath: layout.stateFile.path))
        requireTrue(FileManager.default.fileExists(atPath: layout.manifestCacheFile.path))
        let metadata = try StateStore.loadMetadata(layout: layout)
        requireEqual(metadata.ownerUID, getuid())
        requireEqual(metadata.shellFormat, 2)
        requireEqual(metadata.arcBuild, 91_540)
        let generation = try StateStore.loadGenerationMetadata(at: layout.generationDirectory(1).appendingPathComponent("generation.json"))
        requireEqual(generation.releaseID, "test-2026112602")

        let again = try await installer.install()
        requireEqual(again.result, "already_installed")
        requireEqual(again.generation, 1)
    }

    @Test
    func installRejectsStoreWithGroupWritableSubdirectory() async throws {
        let root = try makeTempDirectory("install-foreign")
        let store = root.appendingPathComponent("Store", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: store.path)

        let seed = root.appendingPathComponent("seed.json")
        try Data("{}".utf8).write(to: seed)
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        let installer = StoreInstaller(
            storeRoot: store,
            options: InstallOptions(
                runtimePayload: runtime,
                seedManifest: seed,
                arcBuild: 91_540,
                rootKeys: [],
                http: HTTPClientOptions(allowInsecureLocalhost: true),
                verificationTools: VerificationTools(
                    verifyCodeSignatures: false,
                    verifyEngineCompatibility: false,
                    performDLCheck: false,
                    engineLoadCheckHelper: testUpdaterExecutable()
                )
            )
        )
        do {
            _ = try await installer.install()
            Issue.record("group-writable store should be rejected")
        } catch {
            requireTrue(String(describing: error).contains("writable") || String(describing: error).contains("write"), "unexpected error \(error)")
        }
    }
}
