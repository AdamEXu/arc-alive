import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

@Suite struct InstallManifestSelectionTests {
    static let seedSerial: UInt64 = 2_026_112_602
    static let seedEngine: UInt64 = 2_026_112_601
    static let liveEngine: UInt64 = 2_026_112_701

    private struct Fixture {
        let root: URL
        let store: URL
        let log: URL
        let keys: UpdaterTestKeys
        let engineAsset: [String: Any]
        let runtime14Asset: [String: Any]
        let runtime15Asset: [String: Any]
        let runtimePayload: URL
        let seed: URL
        let tools: VerificationTools

        func installer(manifestURLs: [String]) -> StoreInstaller {
            var http = HTTPClientOptions(allowInsecureLocalhost: true, retryDelays: [0])
            http.requestTimeout = 5
            http.resourceTimeout = 30
            return StoreInstaller(
                storeRoot: store,
                options: InstallOptions(
                    runtimePayload: runtimePayload,
                    seedManifest: seed,
                    arcBuild: 91_540,
                    manifestURLs: manifestURLs,
                    rootKeys: keys.rootAnchors,
                    http: http,
                    verificationTools: tools,
                    logger: UpdateLogger(file: log)
                )
            )
        }

        func liveManifest(serial: UInt64, runtimeAsset: [String: Any]? = nil, expiresOffset: TimeInterval = 60 * 86400, rolloutPercent: Int = 100) -> [String: Any] {
            var manifest = ManifestFactory.manifest(
                serial: serial,
                engineSerial: InstallManifestSelectionTests.liveEngine,
                runtimeSerial: 15,
                engines: [ManifestFactory.engine(serial: InstallManifestSelectionTests.liveEngine, chromium: "159.0.8160.10", asset: engineAsset)],
                runtimes: [ManifestFactory.runtime(serial: 15, asset: runtimeAsset ?? runtime15Asset)],
                expiresOffset: expiresOffset,
                issuedOffset: min(-3600, expiresOffset - 3600)
            )
            var release = manifest["release"] as! [String: Any]
            release["rollout_percent"] = rolloutPercent
            manifest["release"] = release
            return manifest
        }

        func publish(_ envelope: Data) throws -> URL {
            let directory = root.appendingPathComponent("site", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try envelope.write(to: directory.appendingPathComponent("stable.json"))
            return directory
        }

        func logText() -> String {
            (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        }
    }

    private func makeFixture(_ name: String) throws -> Fixture {
        let root = try makeTempDirectory(name)
        let serverRoot = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        let keys = try UpdaterTestKeys.load()
        let engine = try FixtureFactory.createEngineFixture(in: root)
        let engineZip = try FixtureFactory.packageEngine(fixture: engine, into: serverRoot)
        _ = try FixtureFactory.createRuntimeAsset(into: serverRoot, certificateSHA1: engine.certificateSHA1)
        let runtimePayload = serverRoot.appendingPathComponent("runtime-payload", isDirectory: true)
        try Data("runtime 14 dylib\n".utf8).write(to: runtimePayload.appendingPathComponent("ArcKeepAlive.dylib"))
        let runtime14 = try FixtureFactory.packagePayload(payload: runtimePayload, into: serverRoot, name: "runtime-14.zip", certificateSHA1: engine.certificateSHA1)
        let runtime15Payload = serverRoot.appendingPathComponent("runtime-15-payload", isDirectory: true)
        try FileManager.default.copyItem(at: runtimePayload, to: runtime15Payload)
        try Data("runtime 15 dylib\n".utf8).write(to: runtime15Payload.appendingPathComponent("ArcKeepAlive.dylib"))
        let runtime15 = try FixtureFactory.packagePayload(payload: runtime15Payload, into: serverRoot, name: "runtime-15.zip", certificateSHA1: engine.certificateSHA1)

        func json(_ asset: AssetFixture, urls: [String]) -> [String: Any] {
            ManifestFactory.asset(urls: urls, size: asset.size, sha256: asset.sha256, unpackedSize: asset.unpackedSize, treeSHA256: asset.treeSHA256, certificateSHA1: asset.certificateSHA1)
        }
        let engineAsset = json(engineZip, urls: [engineZip.zipFile.absoluteURL.absoluteString])
        let runtime14Asset = json(runtime14, urls: ["https://example.invalid/runtime-14.zip"])
        let runtime15Asset = json(runtime15, urls: [runtime15.zipFile.absoluteURL.absoluteString])
        let seedManifest = ManifestFactory.manifest(
            serial: Self.seedSerial,
            engineSerial: Self.seedEngine,
            runtimeSerial: 14,
            engines: [ManifestFactory.engine(serial: Self.seedEngine, chromium: "159.0.8154.34", asset: engineAsset)],
            runtimes: [ManifestFactory.runtime(serial: 14, asset: runtime14Asset)]
        )
        let seed = root.appendingPathComponent("seed.json")
        try ManifestFactory.signedEnvelope(keys: keys, manifest: seedManifest).write(to: seed)
        let tools = VerificationTools(
            checkEngineScript: engine.checkEngineScript,
            arcBinary: engine.arcBinary,
            verifyCodeSignatures: engine.isCodeSigned,
            verifyEngineCompatibility: true,
            performDLCheck: true,
            engineLoadCheckHelper: testUpdaterExecutable()
        )
        return Fixture(
            root: root,
            store: root.appendingPathComponent("Store", isDirectory: true),
            log: root.appendingPathComponent("install.log"),
            keys: keys,
            engineAsset: engineAsset,
            runtime14Asset: runtime14Asset,
            runtime15Asset: runtime15Asset,
            runtimePayload: runtimePayload,
            seed: seed,
            tools: tools
        )
    }

    private func install(_ fixture: Fixture, serving envelope: Data) async throws -> InstallResult {
        let server = TestHTTPServer(root: try fixture.publish(envelope))
        try server.start()
        defer { server.stop() }
        return try await fixture.installer(manifestURLs: [server.url("stable.json")]).install()
    }

    private func requireSeedInstalled(_ fixture: Fixture, _ result: InstallResult, reason: String) throws {
        requireEqual(result.engineSerial, Self.seedEngine)
        requireEqual(result.runtimeSerial, 14)
        let dylib = StoreLayout(root: fixture.store).runtimeDirectory(serial: 14).appendingPathComponent("ArcKeepAlive.dylib")
        let installed = try String(contentsOf: dylib, encoding: .utf8)
        requireEqual(installed, "runtime 14 dylib\n")
        let state = try StateStore.loadState(layout: StoreLayout(root: fixture.store))
        requireEqual(state.channels["stable"]?.highestManifestSerial, Self.seedSerial)
        let log = fixture.logText()
        requireTrue(log.contains("install_manifest_chosen") && log.contains("source=seed"), log)
        requireTrue(log.contains(reason), "missing \(reason) in \(log)")
    }

    @Test
    func newerLiveManifestIsInstalledWithItsRuntimeAndEngine() async throws {
        let fixture = try makeFixture("select-live-newer")
        let live = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: Self.seedSerial + 1))
        let result = try await install(fixture, serving: live)
        requireEqual(result.result, "installed")
        requireEqual(result.engineSerial, Self.liveEngine)
        requireEqual(result.runtimeSerial, 15)
        let layout = StoreLayout(root: fixture.store)
        let dylib = try String(contentsOf: layout.runtimeDirectory(serial: 15).appendingPathComponent("ArcKeepAlive.dylib"), encoding: .utf8)
        requireEqual(dylib, "runtime 15 dylib\n")
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: Self.liveEngine).appendingPathComponent("ArcCore.framework/Versions/A/ArcCore").path))
        requireTrue(!FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: 14).path))
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: Self.seedEngine).path))
        let runtimeLink = try FileManager.default.destinationOfSymbolicLink(atPath: layout.generationDirectory(1).appendingPathComponent("Runtime").path)
        requireEqual(runtimeLink, "../../Runtimes/15")
        let state = try StateStore.loadState(layout: layout)
        requireEqual(state.channels["stable"]?.highestManifestSerial, Self.seedSerial + 1)
        let log = fixture.logText()
        requireTrue(log.contains("install_manifest_chosen") && log.contains("source=live") && log.contains("serial=\(Self.seedSerial + 1)"), log)
    }

    @Test(arguments: [Self.seedSerial, Self.seedSerial - 1])
    func liveManifestNotNewerThanTheSeedIsIgnored(serial: UInt64) async throws {
        let fixture = try makeFixture("select-live-not-newer")
        let live = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: serial))
        let result = try await install(fixture, serving: live)
        try requireSeedInstalled(fixture, result, reason: "is not newer than seed serial")
    }

    @Test
    func liveManifestWithABadSignatureIsIgnored() async throws {
        let fixture = try makeFixture("select-live-bad-signature")
        let envelope = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: Self.seedSerial + 1))
        var object = try JSONSerialization.jsonObject(with: envelope) as! [String: Any]
        var signatures = object["signatures"] as! [[String: Any]]
        signatures[0]["sig"] = try fixture.keys.release.signature(for: Data("not the payload".utf8)).base64EncodedString()
        object["signatures"] = signatures
        let result = try await install(fixture, serving: try CanonicalJSON.encode(object))
        try requireSeedInstalled(fixture, result, reason: "live manifest unusable")
    }

    @Test
    func expiredLiveManifestIsIgnored() async throws {
        let fixture = try makeFixture("select-live-expired")
        let live = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: Self.seedSerial + 1, expiresOffset: -60))
        let result = try await install(fixture, serving: live)
        try requireSeedInstalled(fixture, result, reason: "live manifest unusable")
    }

    @Test
    func unreachableLiveManifestFallsBackToTheSeed() async throws {
        let fixture = try makeFixture("select-live-unreachable")
        let result = try await fixture.installer(manifestURLs: ["http://127.0.0.1:1/stable.json"]).install()
        try requireSeedInstalled(fixture, result, reason: "live manifest unusable")
    }

    @Test
    func offlineInstallNeverFetchesTheLiveManifest() async throws {
        let fixture = try makeFixture("select-offline")
        let live = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: Self.seedSerial + 1))
        let site = try fixture.publish(live)
        let server = TestHTTPServer(root: site)
        try server.start()
        defer { server.stop() }
        let installer = fixture.installer(manifestURLs: [server.url("stable.json")])
        installer.options.offline = true
        let result = try await installer.install()
        try requireSeedInstalled(fixture, result, reason: "reason=offline")
        requireTrue(!FileManager.default.fileExists(atPath: site.appendingPathComponent(".access-log").path))
    }

    @Test
    func liveReleaseOutsideTheRolloutFallsBackToTheSeed() async throws {
        let fixture = try makeFixture("select-live-rollout")
        let live = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: Self.seedSerial + 1, rolloutPercent: 0))
        let result = try await install(fixture, serving: live)
        try requireSeedInstalled(fixture, result, reason: "offers nothing to this install")
    }

    @Test
    func liveRuntimeWithABadHashFailsWithoutCreatingTheStore() async throws {
        let fixture = try makeFixture("select-live-bad-runtime")
        var badRuntime = fixture.runtime15Asset
        badRuntime["sha256"] = String(repeating: "0", count: 64)
        let live = try ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: fixture.liveManifest(serial: Self.seedSerial + 1, runtimeAsset: badRuntime))
        do {
            _ = try await install(fixture, serving: live)
            Issue.record("a runtime that does not match the manifest must not install")
        } catch {
        }
        requireTrue(!FileManager.default.fileExists(atPath: fixture.store.path), "a failed first install left the store behind")
        let log = fixture.logText()
        requireTrue(log.contains("source=live") && log.contains("install_runtime_download"), log)
        requireTrue(!log.contains("install_completed"), log)
    }
}
