import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

@Suite struct StoreInstallerTests {
    private func makeInstaller(_ name: String, stalePayload: Bool = false) throws -> (store: URL, installer: StoreInstaller) {
        let root = try makeTempDirectory(name)
        let serverRoot = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        let keys = try UpdaterTestKeys.load()
        let engine = try FixtureFactory.createEngineFixture(in: root)
        let engineAsset = try FixtureFactory.packageEngine(fixture: engine, into: serverRoot)
        _ = try FixtureFactory.createRuntimeAsset(into: serverRoot, certificateSHA1: engine.certificateSHA1)
        let runtimePayload = serverRoot.appendingPathComponent("runtime-payload", isDirectory: true)
        try Data("stand-in for the runtime dylib\n".utf8).write(to: runtimePayload.appendingPathComponent("ArcKeepAlive.dylib"))
        let runtimeAsset = try FixtureFactory.packagePayload(payload: runtimePayload, into: serverRoot, name: "runtime.zip", certificateSHA1: engine.certificateSHA1)
        let engineAssetJSON = ManifestFactory.asset(
            urls: [engineAsset.zipFile.absoluteURL.absoluteString],
            size: engineAsset.size,
            sha256: engineAsset.sha256,
            unpackedSize: engineAsset.unpackedSize,
            treeSHA256: engineAsset.treeSHA256,
            certificateSHA1: engineAsset.certificateSHA1
        )
        if stalePayload {
            try Data("older runtime\n".utf8).write(to: runtimePayload.appendingPathComponent("ArcKeepAlive.dylib"))
        }
        let runtimeAssetJSON = ManifestFactory.asset(
            urls: [stalePayload ? runtimeAsset.zipFile.absoluteURL.absoluteString : "https://example.invalid/runtime.zip"],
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
                offline: true,
                rootKeys: keys.rootAnchors,
                http: http,
                verificationTools: tools
            )
        )
        return (store, installer)
    }

    @Test
    func initialInstallCreatesHardenedStoreAndFirstGeneration() async throws {
        let (store, installer) = try makeInstaller("install")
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

        installer.options.arcBuild = 93_916
        let newerShell = try await installer.install()
        requireEqual(newerShell.result, "already_installed")
        let updatedMetadata = try StateStore.loadMetadata(layout: layout)
        requireEqual(updatedMetadata.arcBuild, 93_916)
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

    @Test
    func rerunRepairsAnActiveGenerationWhoseEngineWasDeleted() async throws {
        let (store, installer) = try makeInstaller("install-repair")
        _ = try await installer.install()
        let layout = StoreLayout(root: store)
        var before = stat()
        requireEqual(lstat(layout.runLockFile.path, &before), 0)
        try FileManager.default.removeItem(at: layout.engineDirectory(serial: 2_026_112_601))

        let repaired = try await installer.install()
        requireEqual(repaired.result, "installed")
        requireEqual(repaired.generation, 2)
        let activeTarget = try FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
        requireEqual(activeTarget, "Generations/2")
        requireTrue(FileManager.default.fileExists(atPath: layout.activeLink.appendingPathComponent("ArcCore.framework/Versions/A/ArcCore").path))
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).appendingPathComponent("engine.json").path))
        var after = stat()
        requireEqual(lstat(layout.runLockFile.path, &after), 0)
        requireEqual(before.st_ino, after.st_ino)
        let state = try StateStore.loadState(layout: layout)
        requireEqual(state.channels["stable"]?.highestManifestSerial, 2_026_112_602)
    }

    @Test
    func rerunReplacesADamagedRuntime() async throws {
        let (store, installer) = try makeInstaller("install-runtime-repair")
        _ = try await installer.install()
        let layout = StoreLayout(root: store)
        let dylib = layout.runtimeDirectory(serial: 14).appendingPathComponent("ArcKeepAlive.dylib")
        let original = try Data(contentsOf: dylib)
        try FileManager.default.removeItem(at: dylib)

        let repaired = try await installer.install()
        requireEqual(repaired.result, "installed")
        let restored = try Data(contentsOf: dylib)
        requireEqual(restored, original)
    }

    @Test
    func activationWaitsForRunningArc() async throws {
        let (store, installer) = try makeInstaller("install-running")
        _ = try await installer.install()
        let layout = StoreLayout(root: store)
        try FileManager.default.removeItem(at: layout.activeLink)
        let descriptor = open(layout.runLockFile.path, O_RDONLY)
        requireTrue(descriptor >= 0)
        defer { close(descriptor) }
        requireEqual(flock(descriptor, LOCK_SH), 0)
        do {
            _ = try await installer.install()
            Issue.record("activation should refuse while run.lock is held")
        } catch UpdaterError.lockBusy {
        }
        var status = stat()
        requireTrue(lstat(layout.activeLink.path, &status) != 0)
    }

    @Test
    func installRefusesAStoreRootThatIsASymlink() async throws {
        let root = try makeTempDirectory("install-symlink-root")
        let target = root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        let store = root.appendingPathComponent("Store")
        try FileManager.default.createSymbolicLink(at: store, withDestinationURL: target)
        let seed = root.appendingPathComponent("seed.json")
        try Data("{}".utf8).write(to: seed)
        let installer = StoreInstaller(
            storeRoot: store,
            options: InstallOptions(
                runtimePayload: root,
                seedManifest: seed,
                arcBuild: 91_540,
                rootKeys: [],
                verificationTools: VerificationTools(verifyCodeSignatures: false, verifyEngineCompatibility: false, performDLCheck: false)
            )
        )
        do {
            _ = try await installer.install()
            Issue.record("a symlinked store root should be rejected")
        } catch {
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        requireEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let contents = try FileManager.default.contentsOfDirectory(atPath: target.path)
        requireEqual(contents, [])
    }

    @Test
    func installDownloadsTheRuntimeWhenThePayloadIsNotTheOneTheManifestNames() async throws {
        let (store, installer) = try makeInstaller("install-runtime-download", stalePayload: true)
        let result = try await installer.install()
        requireEqual(result.result, "installed")
        let dylib = StoreLayout(root: store).runtimeDirectory(serial: 14).appendingPathComponent("ArcKeepAlive.dylib")
        let installed = try String(contentsOf: dylib, encoding: .utf8)
        requireEqual(installed, "stand-in for the runtime dylib\n")
    }

    @Test
    func failedFirstInstallRemovesOnlyAStoreCreatedInThisRun() async throws {
        let root = try makeTempDirectory("install-failure-cleanup")
        let store = root.appendingPathComponent("Store", isDirectory: true)
        let installer = try makeInvalidInstaller(store: store, root: root)
        do {
            _ = try await installer.install()
            Issue.record("invalid seed should fail")
        } catch {
        }
        requireTrue(!FileManager.default.fileExists(atPath: store.path))

        let existingRoot = try makeTempDirectory("install-failure-existing")
        let existingStore = existingRoot.appendingPathComponent("Store", isDirectory: true)
        try FileManager.default.createDirectory(at: existingStore, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: existingStore.path)
        let sentinel = existingStore.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        let existingInstaller = try makeInvalidInstaller(store: existingStore, root: existingRoot)
        do {
            _ = try await existingInstaller.install()
            Issue.record("invalid seed should fail")
        } catch {
        }
        requireTrue(FileManager.default.fileExists(atPath: existingStore.path))
        requireTrue(FileManager.default.fileExists(atPath: sentinel.path))
    }

    private func makeInvalidInstaller(store: URL, root: URL) throws -> StoreInstaller {
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        let seed = root.appendingPathComponent("missing-seed.json")
        return StoreInstaller(
            storeRoot: store,
            options: InstallOptions(
                runtimePayload: runtime,
                seedManifest: seed,
                arcBuild: 91_540,
                offline: true,
                rootKeys: [],
                verificationTools: VerificationTools(verifyCodeSignatures: false, verifyEngineCompatibility: false, performDLCheck: false)
            )
        )
    }
}
