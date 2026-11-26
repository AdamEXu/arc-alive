import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

struct EndToEndFixture {
    let root: URL
    let store: URL
    let serverRoot: URL
    let server: TestHTTPServer
    let keys: UpdaterTestKeys
    let engine: EngineBuildFixture
    let engineAsset: AssetFixture
    let runtimeAsset: AssetFixture
    let tools: VerificationTools
    let manifestURL: String

    func manifestData(
        serial: UInt64 = 2_026_112_602,
        engineSerial: UInt64 = 2_026_112_601,
        runtimeSerial: UInt64 = 14,
        expiresOffset: TimeInterval = 60 * 86400,
        issuedOffset: TimeInterval = -3600
    ) throws -> Data {
        let engineAssetJSON = ManifestFactory.asset(
            urls: [server.url(interruptBytes == 0 ? "engine.zip" : "interrupt/engine.zip")],
            size: engineAsset.size,
            sha256: engineAsset.sha256,
            unpackedSize: engineAsset.unpackedSize,
            treeSHA256: engineAsset.treeSHA256,
            certificateSHA1: engineAsset.certificateSHA1
        )
        let runtimeAssetJSON = ManifestFactory.asset(
            urls: [server.url("runtime.zip")],
            size: runtimeAsset.size,
            sha256: runtimeAsset.sha256,
            unpackedSize: runtimeAsset.unpackedSize,
            treeSHA256: runtimeAsset.treeSHA256,
            certificateSHA1: runtimeAsset.certificateSHA1
        )
        let manifest = ManifestFactory.manifest(
            serial: serial,
            engineSerial: engineSerial,
            runtimeSerial: runtimeSerial,
            engines: [ManifestFactory.engine(serial: engineSerial, chromium: "159.0.8154.34", asset: engineAssetJSON)],
            runtimes: [ManifestFactory.runtime(serial: runtimeSerial, asset: runtimeAssetJSON)],
            expiresOffset: expiresOffset,
            issuedOffset: issuedOffset
        )
        return try ManifestFactory.signedEnvelope(keys: keys, manifest: manifest)
    }

    var interruptBytes: Int {
        server.interruptBytes
    }

    func writeManifest(_ data: Data) throws {
        try data.write(to: serverRoot.appendingPathComponent("stable.json"))
    }

    func coordinator() -> UpdateCoordinator {
        makeCoordinator(store: store, manifestURL: manifestURL, keys: keys, tools: tools)
    }
}

func makeEndToEndFixture(name: String, interruptBytes: Int = 0) throws -> EndToEndFixture {
    let root = try makeTempDirectory(name)
    let store = root.appendingPathComponent("Store", isDirectory: true)
    let serverRoot = root.appendingPathComponent("server", isDirectory: true)
    try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
    try seedStore(root: store)
    let server = TestHTTPServer(root: serverRoot, interruptBytes: interruptBytes)
    try server.start()
    let keys = try UpdaterTestKeys.load()
    let engine = try FixtureFactory.createSignedEngineFixture(in: root)
    let engineAsset = try FixtureFactory.packageEngine(fixture: engine, into: serverRoot)
    let runtimeAsset = try FixtureFactory.createRuntimeAsset(into: serverRoot, certificateSHA1: engine.certificateSHA1)
    let tools = VerificationTools(
        checkEngineScript: engine.checkEngineScript,
        arcBinary: engine.arcBinary,
        verifyCodeSignatures: true,
        verifyEngineCompatibility: true,
        performDLCheck: true
    )
    let fixture = EndToEndFixture(
        root: root,
        store: store,
        serverRoot: serverRoot,
        server: server,
        keys: keys,
        engine: engine,
        engineAsset: engineAsset,
        runtimeAsset: runtimeAsset,
        tools: tools,
        manifestURL: server.url("stable.json")
    )
    try fixture.writeManifest(fixture.manifestData())
    return fixture
}

@Suite(.serialized) struct UpdateEndToEndTests {
    @Test
    func noUpdateWhenAlreadyCurrent() async throws {
        let fixture = try makeEndToEndFixture(name: "no-update")
        defer { fixture.server.stop() }
        try fixture.writeManifest(fixture.manifestData(engineSerial: 1_000, runtimeSerial: 13))
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "no_update")
        requireEqual(outcome.state, "idle")
        let status = try fixture.coordinator().status()
        requireEqual(status.channels["stable"]?.highestManifestSerial, 2_026_112_602)
    }

    @Test
    func updateIsDownloadedVerifiedAndStaged() async throws {
        let fixture = try makeEndToEndFixture(name: "staged")
        defer { fixture.server.stop() }
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "update_staged")
        requireEqual(outcome.state, "staged")
        requireEqual(outcome.generation, 2)

        let layout = StoreLayout(root: fixture.store)
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).appendingPathComponent("ArcCore.framework").path))
        requireTrue(FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: 14).appendingPathComponent("runtime.json").path))
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(2).appendingPathComponent("generation.json").path))
        let engineLink = try FileManager.default.destinationOfSymbolicLink(atPath: layout.generationDirectory(2).appendingPathComponent("ArcCore.framework").path)
        requireEqual(engineLink, "../../Engines.noindex/2026112601/ArcCore.framework")
        let runtimeLink = try FileManager.default.destinationOfSymbolicLink(atPath: layout.generationDirectory(2).appendingPathComponent("Runtime").path)
        requireEqual(runtimeLink, "../../Runtimes/14")
        let active = try FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
        requireEqual(active, "Generations/1")
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
        requireEqual(status.stagedGeneration, 2)
    }

    @Test
    func interruptedDownloadResumesFromPartFile() async throws {
        let fixture = try makeEndToEndFixture(name: "resume", interruptBytes: 1024)
        defer { fixture.server.stop() }
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("first interrupted download should fail")
        } catch {
        }
        var status = try fixture.coordinator().status()
        requireEqual(status.state, "downloading")
        requireTrue(status.transaction != nil)
        let partPath = status.transaction?.assets.first(where: { $0.kind == .engine })?.partFile
        guard let partPath else {
            Issue.record("missing interrupted part file")
            return
        }
        let partialSize = try FileUtilities.fileSize(at: URL(fileURLWithPath: partPath))
        requireTrue(partialSize > 0)
        requireTrue(partialSize < fixture.engineAsset.size)

        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "update_staged")
        status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
    }

    @Test
    func assetHashMismatchIsRejectedAndCleanedUp() async throws {
        let fixture = try makeEndToEndFixture(name: "hash-mismatch")
        defer { fixture.server.stop() }
        var bytes = try Data(contentsOf: fixture.engineAsset.zipFile)
        bytes[bytes.count - 1] ^= 0xff
        try bytes.write(to: fixture.engineAsset.zipFile)
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("hash mismatch should fail")
        } catch {
            requireTrue(String(describing: error).contains("SHA-256 mismatch"), "unexpected error \(error)")
        }
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "idle")
        requireTrue(status.transaction == nil)
        let layout = StoreLayout(root: fixture.store)
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).path))
    }

    @Test
    func tamperedManifestIsRejected() async throws {
        let fixture = try makeEndToEndFixture(name: "tampered-manifest")
        defer { fixture.server.stop() }
        var manifest = try fixture.manifestData()
        let index = manifest.index(manifest.startIndex, offsetBy: min(80, manifest.count - 1))
        manifest[index] = manifest[index] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
        try fixture.writeManifest(manifest)
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("tampered manifest should fail")
        } catch {
        }
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "idle")
        requireTrue(status.channels["stable"] == nil || status.channels["stable"]?.highestManifestSerial == 0)
    }

    @Test
    func expiredManifestIsRejected() async throws {
        let fixture = try makeEndToEndFixture(name: "expired-manifest")
        defer { fixture.server.stop() }
        try fixture.writeManifest(fixture.manifestData(expiresOffset: -86_400, issuedOffset: -172_800))
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("expired manifest should fail")
        } catch {
            requireTrue(String(describing: error).contains("expired"), "unexpected error \(error)")
        }
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "idle")
    }

    @Test
    func insufficientDiskSpaceIsRejectedBeforeDownload() async throws {
        let fixture = try makeEndToEndFixture(name: "disk-full")
        defer { fixture.server.stop() }
        let coordinator = fixture.coordinator()
        coordinator.availableCapacityOverride = 1
        do {
            _ = try await coordinator.check(manual: true)
            Issue.record("low disk space should fail")
        } catch {
            requireTrue(String(describing: error).contains("not enough disk space"), "unexpected error \(error)")
        }
        let layout = StoreLayout(root: fixture.store)
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).path))
    }

    @Test
    func concurrentInvocationFailsOnUpdateLock() async throws {
        let fixture = try makeEndToEndFixture(name: "lock")
        defer { fixture.server.stop() }
        let lock = try UpdateLock(layout: StoreLayout(root: fixture.store))
        defer { _ = lock }
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("concurrent check should fail")
        } catch {
            requireTrue(error is UpdaterError, "unexpected error type \(error)")
            requireEqual(String(describing: error), String(describing: UpdaterError.lockBusy))
        }
    }

    @Test
    func crashBeforeGenerationRenameRecoversToStaged() async throws {
        let fixture = try makeEndToEndFixture(name: "crash-recovery")
        defer { fixture.server.stop() }
        let crashing = fixture.coordinator()
        crashing.crashFaultPoint = .beforeGenerationRename
        do {
            _ = try await crashing.check(manual: true)
            Issue.record("fault injection should stop the first check")
        } catch {
        }
        var status = try fixture.coordinator().status()
        requireEqual(status.state, "verifying")
        requireTrue(status.transaction != nil)

        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "update_staged")
        status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
        requireEqual(status.stagedGeneration, 2)
    }
}
