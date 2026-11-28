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
        issuedOffset: TimeInterval = -3600,
        engineURLs: [String]? = nil,
        holds: [UInt64] = [],
        rollback: [String: Any]? = nil,
        enginesOverride: [[String: Any]]? = nil,
        engineAssetOverride: AssetFixture? = nil,
        engineUnpackedSizeOverride: UInt64? = nil
    ) throws -> Data {
        let engineAsset = engineAssetOverride ?? self.engineAsset
        let engineAssetJSON = ManifestFactory.asset(
            urls: engineURLs ?? [server.url(interruptBytes == 0 ? "engine.zip" : "interrupt/engine.zip")],
            size: engineAsset.size,
            sha256: engineAsset.sha256,
            unpackedSize: engineUnpackedSizeOverride ?? engineAsset.unpackedSize,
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
            engines: enginesOverride ?? [ManifestFactory.engine(serial: engineSerial, chromium: "159.0.8154.34", asset: engineAssetJSON)],
            runtimes: [ManifestFactory.runtime(serial: runtimeSerial, asset: runtimeAssetJSON)],
            expiresOffset: expiresOffset,
            issuedOffset: issuedOffset,
            holds: holds,
            rollback: rollback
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
    let engine = try FixtureFactory.createEngineFixture(in: root)
    let engineAsset = try FixtureFactory.packageEngine(fixture: engine, into: serverRoot)
    let runtimeAsset = try FixtureFactory.createRuntimeAsset(into: serverRoot, certificateSHA1: engine.certificateSHA1)
    let tools = VerificationTools(
        checkEngineScript: engine.checkEngineScript,
        arcBinary: engine.arcBinary,
        verifyCodeSignatures: engine.isCodeSigned,
        verifyEngineCompatibility: true,
        performDLCheck: true,
        engineLoadCheckHelper: testUpdaterExecutable()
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

final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }

    func objects() -> [[String: Any]] {
        lock.lock()
        let copy = lines
        lock.unlock()
        return copy.compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    func eventNames() -> [String] {
        objects().compactMap { $0["event"] as? String }
    }
}

@Suite struct UpdateEndToEndTests {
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
        requireEqual(outcome.result, "staged")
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
        let metadata = try StateStore.loadGenerationMetadata(at: layout.generationDirectory(2).appendingPathComponent("generation.json"))
        requireEqual(metadata.releaseID, "test-2026112602")
        requireEqual(metadata.releaseBuild, 2_026_112_601)
        requireEqual(metadata.releaseTitle, "Arc Alive test-2026112602")
        requireEqual(metadata.critical, false)
        let notes = String(decoding: try Data(contentsOf: layout.generationDirectory(2).appendingPathComponent("release-notes.html")), as: UTF8.self)
        requireTrue(notes.contains("Signed fixture notes"))
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
        requireEqual(status.stagedGeneration, 2)
    }


    @Test
    func remoteRollbackIsRecordedAndCompletedAtActivation() async throws {
        let fixture = try makeEndToEndFixture(name: "remote-rollback")
        defer { fixture.server.stop() }
        let staged = try await fixture.coordinator().check(manual: true)
        requireEqual(staged.result, "staged")
        let support = fixture.root.appendingPathComponent("lifecycle-support", isDirectory: true)
        let profile = fixture.root.appendingPathComponent("Profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            profileDirectory: profile,
            userStateFile: support.appendingPathComponent("user-state.json"),
            backupRoot: support.appendingPathComponent("Profile Backups", isDirectory: true),
            arcApplication: fixture.root.appendingPathComponent("Test Applications/Arc.app", isDirectory: true)
        ))
        let initialActivation = try lifecycle.activate()
        requireEqual(initialActivation.result, "activated")
        let initialCommit = try lifecycle.commit()
        requireEqual(initialCommit.result, "committed")

        let engineAssetJSON = ManifestFactory.asset(
            urls: [fixture.server.url("engine.zip")],
            size: fixture.engineAsset.size,
            sha256: fixture.engineAsset.sha256,
            unpackedSize: fixture.engineAsset.unpackedSize,
            treeSHA256: fixture.engineAsset.treeSHA256,
            certificateSHA1: fixture.engineAsset.certificateSHA1
        )
        let engines = [
            ManifestFactory.engine(serial: 2_026_112_603, chromium: "159.0.8154.34", asset: engineAssetJSON),
            ManifestFactory.engine(serial: 2_026_112_601, chromium: "159.0.8154.34", asset: engineAssetJSON),
            ManifestFactory.engine(serial: 1_000, chromium: "158.0.0.0", asset: engineAssetJSON)
        ]
        try fixture.writeManifest(fixture.manifestData(
            serial: 2_026_112_603,
            engineSerial: 2_026_112_603,
            rollback: ["from": 2_026_112_601, "to": 1_000],
            enginesOverride: engines
        ))
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "rollback_available")
        requireEqual(outcome.state, "rolling_back")
        requireEqual(outcome.generation, 1)
        var state = try StateStore.loadState(layout: StoreLayout(root: fixture.store))
        requireEqual(state.phase, .rollingBack)
        requireEqual(state.rollback?.reason, "remote")

        let activation = try lifecycle.activate()
        requireEqual(activation.result, "rolled_back")
        let active = try FileManager.default.destinationOfSymbolicLink(atPath: StoreLayout(root: fixture.store).activeLink.path)
        requireEqual(active, "Generations/1")
        state = try StateStore.loadState(layout: StoreLayout(root: fixture.store))
        requireEqual(state.phase, .idle)
        requireTrue(state.quarantinedEngineSerials.contains(2_026_112_601))
        let userState = try UserStateStore.load(from: support.appendingPathComponent("user-state.json"))
        requireEqual(userState.pendingNotice?.kind, "rollback")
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
        requireEqual(outcome.result, "staged")
        status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
    }

    @Test
    func crashingEngineLoadCheckIsIsolatedAndQuarantinesAfterTwoAttempts() async throws {
        let fixture = try makeEndToEndFixture(name: "dlopen-crash")
        defer { fixture.server.stop() }
        let crashRoot = try makeTempDirectory("crashing-engine")
        let crashingEngine = try FixtureFactory.createEngineFixture(in: crashRoot, crashesOnLoad: true)
        let crashingAsset = try FixtureFactory.packageEngine(fixture: crashingEngine, into: fixture.serverRoot)
        try fixture.writeManifest(fixture.manifestData(engineAssetOverride: crashingAsset))
        let serialKey = String(2_026_112_601)

        for attempt in 1...2 {
            do {
                _ = try await fixture.coordinator().check(manual: true)
                Issue.record("crashing engine load check should fail attempt \(attempt)")
            } catch {
                requireTrue(String(describing: error).contains("engine load check crashed"), "unexpected error \(error)")
            }
            let state = try StateStore.loadState(layout: StoreLayout(root: fixture.store))
            requireEqual(state.engineLoadCrashAttempts[serialKey], attempt)
            requireEqual(state.retryAttempt, attempt)
            requireEqual(state.quarantinedEngineSerials.contains(2_026_112_601), attempt == 2)
            requireTrue(state.transaction == nil)
        }

        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "no_update")
        requireEqual(outcome.reason, "quarantined")
    }

    @Test
    func freeSpaceIsRecheckedWhenResumingDownload() async throws {
        let fixture = try makeEndToEndFixture(name: "resume-space", interruptBytes: 1024)
        defer { fixture.server.stop() }
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("first interrupted download should fail")
        } catch {
        }
        guard let partPath = try fixture.coordinator().status().transaction?.assets.first(where: { $0.kind == .engine })?.partFile else {
            Issue.record("missing interrupted part file")
            return
        }
        let partialSize = try FileUtilities.fileSize(at: URL(fileURLWithPath: partPath))

        let coordinator = fixture.coordinator()
        coordinator.availableCapacityOverride = 1
        do {
            _ = try await coordinator.check(manual: true)
            Issue.record("resumed download should fail the free-space recheck")
        } catch {
            requireTrue(String(describing: error).contains("not enough disk space"), "unexpected error \(error)")
        }
        let sizeAfterFailure = try FileUtilities.fileSize(at: URL(fileURLWithPath: partPath))
        requireEqual(sizeAfterFailure, partialSize)
        let statusAfterFailure = try coordinator.status()
        requireTrue(statusAfterFailure.transaction != nil)

        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "staged")
    }

    @Test
    func engineExtractionCapIsEnforcedBeforeTreeVerification() async throws {
        let fixture = try makeEndToEndFixture(name: "extraction-cap")
        defer { fixture.server.stop() }
        try fixture.writeManifest(fixture.manifestData(engineUnpackedSizeOverride: fixture.engineAsset.unpackedSize - 1))
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("an engine over its unpacked size cap should fail")
        } catch {
            requireTrue(String(describing: error).contains("unpacked size mismatch"), "unexpected error \(error)")
        }
        let layout = StoreLayout(root: fixture.store)
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).path))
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
        requireEqual(outcome.result, "staged")
        status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
        requireEqual(status.stagedGeneration, 2)
    }

    @Test
    func crashAfterGenerationRenameRecoversToStaged() async throws {
        let fixture = try makeEndToEndFixture(name: "crash-after-rename")
        defer { fixture.server.stop() }
        let crashing = fixture.coordinator()
        crashing.crashFaultPoint = .afterGenerationRename
        do {
            _ = try await crashing.check(manual: true)
            Issue.record("fault injection should stop the first check")
        } catch {
        }
        let layout = StoreLayout(root: fixture.store)
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))
        var status = try fixture.coordinator().status()
        requireEqual(status.state, "verifying")
        requireTrue(status.transaction != nil)

        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "staged")
        status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
        requireEqual(status.stagedGeneration, 2)
    }

    @Test
    func noStageRecordsAvailableUpdateWithoutDownloading() async throws {
        let fixture = try makeEndToEndFixture(name: "no-stage")
        defer { fixture.server.stop() }
        let coordinator = fixture.coordinator()
        let outcome = try await coordinator.check(manual: true, noStage: true)
        requireEqual(outcome.result, "available")
        requireEqual(outcome.state, "idle")

        var status = try coordinator.status()
        requireEqual(status.transaction, nil)
        requireEqual(status.availableUpdate?.releaseID, "test-2026112602")
        requireEqual(status.availableUpdate?.build, 2_026_112_601)
        requireEqual(status.availableUpdate?.title, "Arc Alive test-2026112602")
        requireEqual(status.availableUpdate?.downloadBytes, fixture.engineAsset.size + fixture.runtimeAsset.size)
        let layout = StoreLayout(root: fixture.store)
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).path))

        let staged = try await coordinator.check(manual: true)
        requireEqual(staged.result, "staged")
        status = try coordinator.status()
        requireEqual(status.availableUpdate, nil)
    }

    @Test
    func eventsAreEmittedForAvailableAndStagedChecks() async throws {
        let fixture = try makeEndToEndFixture(name: "events")
        defer { fixture.server.stop() }
        let collector = EventCollector()
        let coordinator = fixture.coordinator()
        coordinator.eventEmitter = UpdateEventEmitter { line in
            collector.append(line)
        }

        _ = try await coordinator.check(manual: true, noStage: true)
        var objects = collector.objects()
        requireEqual(objects.first?["event"] as? String, "checking")
        guard let updateFound = objects.first(where: { $0["event"] as? String == "update_found" }) else {
            Issue.record("missing update_found event")
            return
        }
        let release = updateFound["release"] as? [String: Any]
        requireEqual(release?["id"] as? String, "test-2026112602")
        requireEqual((release?["build"] as? NSNumber)?.uint64Value, 2_026_112_601)
        requireEqual((updateFound["download_bytes"] as? NSNumber)?.uint64Value, fixture.engineAsset.size + fixture.runtimeAsset.size)
        requireEqual(objects.last?["event"] as? String, "result")
        requireEqual(objects.last?["outcome"] as? String, "available")

        collector.clear()
        _ = try await coordinator.check(manual: true)
        objects = collector.objects()
        let names = objects.compactMap { $0["event"] as? String }
        requireTrue(names.contains("download_started"))
        requireTrue(names.contains("download_complete"))
        requireTrue(names.contains("verify_progress"))
        requireTrue(names.contains("staged"))
        requireEqual(objects.last?["event"] as? String, "result")
        requireEqual(objects.last?["outcome"] as? String, "staged")
        let started = objects.first { $0["event"] as? String == "download_started" }
        requireEqual((started?["total_bytes"] as? NSNumber)?.uint64Value, fixture.engineAsset.size + fixture.runtimeAsset.size)
        requireEqual((started?["resumed_bytes"] as? NSNumber)?.uint64Value, 0)
    }

    @Test
    func automaticCheckWithinHourUsesVerifiedManifestCache() async throws {
        let fixture = try makeEndToEndFixture(name: "automatic-cache")
        defer { fixture.server.stop() }
        let coordinator = fixture.coordinator()
        let first = try await coordinator.check(manual: false, noStage: true)
        requireEqual(first.result, "available")
        let logFile = fixture.serverRoot.appendingPathComponent(".access-log")
        let firstLog = String(decoding: try Data(contentsOf: logFile), as: UTF8.self)
        let firstRequests = firstLog.components(separatedBy: .newlines).filter { $0 == "/stable.json" }.count

        let second = try await coordinator.check(manual: false, noStage: true)
        requireEqual(second.result, "available")
        let secondLog = String(decoding: try Data(contentsOf: logFile), as: UTF8.self)
        let secondRequests = secondLog.components(separatedBy: .newlines).filter { $0 == "/stable.json" }.count
        requireEqual(secondRequests, firstRequests)
        let status = try coordinator.status()
        requireTrue(status.lastNetworkCheckAt != nil)
    }

    @Test
    func manifestFallbackURLIsUsedAfterPrimaryIsRejected() async throws {
        let fixture = try makeEndToEndFixture(name: "manifest-fallback")
        defer { fixture.server.stop() }
        let valid = try fixture.manifestData()
        try valid.write(to: fixture.serverRoot.appendingPathComponent("fallback.json"))
        var tampered = valid
        let index = tampered.index(tampered.startIndex, offsetBy: min(80, tampered.count - 1))
        tampered[index] = tampered[index] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
        try fixture.writeManifest(tampered)
        let coordinator = makeCoordinator(
            store: fixture.store,
            manifestURLs: [fixture.server.url("stable.json"), fixture.server.url("fallback.json")],
            keys: fixture.keys,
            tools: fixture.tools
        )
        let outcome = try await coordinator.check(manual: true)
        requireEqual(outcome.result, "staged")
    }

    @Test
    func corruptFirstAssetMirrorFallsBackToNextURL() async throws {
        let fixture = try makeEndToEndFixture(name: "asset-fallback")
        defer { fixture.server.stop() }
        var corrupt = try Data(contentsOf: fixture.engineAsset.zipFile)
        corrupt[corrupt.count - 1] ^= 0xff
        try corrupt.write(to: fixture.serverRoot.appendingPathComponent("engine-corrupt.zip"))
        try fixture.writeManifest(fixture.manifestData(engineURLs: [fixture.server.url("engine-corrupt.zip"), fixture.server.url("engine.zip")]))
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "staged")
    }

    @Test
    func sha256MismatchIsRetriedOnceThenRefusedForTheManifest() async throws {
        let fixture = try makeEndToEndFixture(name: "sha256-two-strikes")
        defer { fixture.server.stop() }
        var corrupt = try Data(contentsOf: fixture.engineAsset.zipFile)
        corrupt[corrupt.count - 1] ^= 0xff
        try corrupt.write(to: fixture.serverRoot.appendingPathComponent("engine-corrupt-only.zip"))
        try fixture.writeManifest(fixture.manifestData(engineURLs: [fixture.server.url("engine-corrupt-only.zip")]))
        let manifestKey = "2026112602"
        var seeded = try StateStore.loadState(layout: StoreLayout(root: fixture.store))
        seeded.refusedAssetHashes = ["2026112501": ["old"], manifestKey: []]
        seeded.sha256MismatchAttempts = ["2026112501": ["old": 1]]
        try StateStore.saveState(seeded, layout: StoreLayout(root: fixture.store))

        for attempt in 1...2 {
            do {
                _ = try await fixture.coordinator().check(manual: true)
                Issue.record("corrupt engine should fail attempt \(attempt)")
            } catch {
                requireTrue(String(describing: error).contains("SHA-256 mismatch"), "unexpected error \(error)")
            }
            let status = try fixture.coordinator().status()
            requireEqual(status.lastError, "verification_failed")
            let state = try StateStore.loadState(layout: StoreLayout(root: fixture.store))
            requireEqual(state.sha256MismatchAttempts[manifestKey]?[fixture.engineAsset.sha256], attempt)
            requireEqual(state.refusedAssetHashes[manifestKey]?.contains(fixture.engineAsset.sha256) ?? false, attempt == 2)
            requireEqual(state.refusedAssetHashes["2026112501"], nil)
            requireEqual(state.sha256MismatchAttempts["2026112501"], nil)
        }

        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "no_update")
        requireEqual(outcome.reason, "verification_failed")
        let status = try fixture.coordinator().status()
        requireEqual(status.lastError, "verification_failed")
        requireTrue(status.transaction == nil)
        let log = String(decoding: try Data(contentsOf: fixture.store.appendingPathComponent("test-update.log")), as: UTF8.self)
        requireTrue(log.contains("sha256_mismatch_refusal"))
        requireTrue(log.contains("asset_refused"))
    }

    @Test
    func alreadyStagedCheckDoesNotCreateAnotherGenerationAndCleansStaleStaging() async throws {
        let fixture = try makeEndToEndFixture(name: "already-staged")
        defer { fixture.server.stop() }
        let first = try await fixture.coordinator().check(manual: true)
        requireEqual(first.result, "staged")
        let layout = StoreLayout(root: fixture.store)
        let stale = layout.stagingDirectory.appendingPathComponent("stale-test-scrap", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)

        let second = try await fixture.coordinator().check(manual: true)
        requireEqual(second.result, "staged")
        requireEqual(second.generation, 2)
        requireTrue(!FileManager.default.fileExists(atPath: layout.generationDirectory(3).path))
        requireTrue(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test
    func holdDiscardsStagedGeneration() async throws {
        let fixture = try makeEndToEndFixture(name: "held-staged")
        defer { fixture.server.stop() }
        let first = try await fixture.coordinator().check(manual: true)
        requireEqual(first.result, "staged")
        let layout = StoreLayout(root: fixture.store)
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))

        try fixture.writeManifest(fixture.manifestData(serial: 2_026_112_603, holds: [2_026_112_601]))
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "no_update")
        requireEqual(outcome.reason, "held")
        requireTrue(!FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).path))
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "idle")
        requireEqual(status.stagedGeneration, nil)
    }

    private func stageAndCache(_ fixture: EndToEndFixture, cachedEnvelope: (EndToEndFixture) throws -> Data) async throws -> StoreLayout {
        let first = try await fixture.coordinator().check(manual: true)
        requireEqual(first.result, "staged")
        let layout = StoreLayout(root: fixture.store)
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))
        var cache = ManifestCache()
        cache.channels["stable"] = ManifestChannelCache(body: try cachedEnvelope(fixture))
        try JSONEncoder().encode(cache).write(to: layout.manifestCacheFile)
        var state = try StateStore.loadState(layout: layout)
        state.channels["stable"] = ChannelTrustState(highestManifestSerial: 2_026_112_603, highestDelegationVersion: 1)
        try StateStore.saveState(state, layout: layout)
        return layout
    }

    private func activationLifecycle(_ fixture: EndToEndFixture, manifestURLs: [String], http: HTTPClientOptions, refreshAge: TimeInterval = 365 * 86400, budget: TimeInterval = 3) throws -> UpdateLifecycle {
        let profile = fixture.root.appendingPathComponent("ActivationProfile", isDirectory: true)
        let support = fixture.root.appendingPathComponent("ActivationSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: profile.appendingPathComponent("Default/Network"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            profileDirectory: profile,
            userStateFile: support.appendingPathComponent("user-state.json"),
            backupRoot: support.appendingPathComponent("Profile Backups", isDirectory: true),
            arcApplication: fixture.root.appendingPathComponent("Test Applications/Arc.app", isDirectory: true),
            channel: "stable",
            manifestURLs: manifestURLs,
            rootKeys: fixture.keys.rootAnchors,
            http: http,
            stagedManifestRefreshAge: refreshAge,
            activationRefreshBudget: budget
        ))
    }

    @Test
    func activationDiscardsStagedGenerationHeldByNewestCachedManifest() async throws {
        let fixture = try makeEndToEndFixture(name: "activation-held")
        defer { fixture.server.stop() }
        let layout = try await stageAndCache(fixture) { try $0.manifestData(serial: 2_026_112_603, holds: [2_026_112_601]) }
        var http = HTTPClientOptions(allowInsecureLocalhost: true)
        http.requestTimeout = 1
        let output = try activationLifecycle(fixture, manifestURLs: [fixture.manifestURL], http: http).activate()
        requireEqual(output.result, "discarded")
        requireEqual(output.reason, "held")
        requireTrue(!FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))
        let finalState = try StateStore.loadState(layout: layout)
        requireEqual(finalState.phase, .idle)
        requireEqual(finalState.stagedGeneration, nil)
        requireTrue(!finalState.quarantinedEngineSerials.contains(2_026_112_601), "a hold can be lifted, so it must not quarantine")
    }

    @Test
    func activationQuarantinesStagedEngineNamedAsRollbackSource() async throws {
        let fixture = try makeEndToEndFixture(name: "activation-rollback")
        defer { fixture.server.stop() }
        let layout = try await stageAndCache(fixture) { fixture in
            let asset = ManifestFactory.asset(urls: [fixture.server.url("engine.zip")], size: fixture.engineAsset.size, sha256: fixture.engineAsset.sha256, unpackedSize: fixture.engineAsset.unpackedSize, treeSHA256: fixture.engineAsset.treeSHA256, certificateSHA1: fixture.engineAsset.certificateSHA1)
            return try fixture.manifestData(
                serial: 2_026_112_603,
                rollback: ["from": 2_026_112_601, "to": 1_000],
                enginesOverride: [
                    ManifestFactory.engine(serial: 2_026_112_601, chromium: "159.0.8154.34", asset: asset),
                    ManifestFactory.engine(serial: 1_000, chromium: "158.0.0.0", asset: asset)
                ]
            )
        }
        let output = try activationLifecycle(fixture, manifestURLs: [fixture.manifestURL], http: HTTPClientOptions(allowInsecureLocalhost: true)).activate()
        requireEqual(output.result, "discarded")
        let finalState = try StateStore.loadState(layout: layout)
        requireEqual(finalState.phase, .idle)
        requireTrue(finalState.quarantinedEngineSerials.contains(2_026_112_601))
    }

    @Test
    func activationIgnoresHoldOnSerialAlreadyRunning() async throws {
        let fixture = try makeEndToEndFixture(name: "activation-held-current")
        defer { fixture.server.stop() }
        let layout = try await stageAndCache(fixture) { try $0.manifestData(serial: 2_026_112_603, holds: [1_000]) }
        let lifecycle = try activationLifecycle(fixture, manifestURLs: [fixture.manifestURL], http: HTTPClientOptions(allowInsecureLocalhost: true))
        let output = try lifecycle.activate()
        requireTrue(output.result != "discarded", "got \(output.result)")
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))
    }

    private func hangingManifestURLs(_ listener: Int32) -> [String] {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) } }
        requireEqual(bound, 0)
        requireEqual(listen(listener, 8), 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        let port = Int(UInt16(bigEndian: address.sin_port))
        return ["http://127.0.0.1:\(port)/stable.json", "http://127.0.0.1:\(port)/fallback.json"]
    }

    @Test
    func activationRefreshStaysWithinItsTimeLimitWhenTheServerHangs() async throws {
        let fixture = try makeEndToEndFixture(name: "activation-hang")
        defer { fixture.server.stop() }
        let layout = try await stageAndCache(fixture) { try $0.manifestData(serial: 2_026_112_603, holds: [14]) }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        requireTrue(listener >= 0)
        defer { close(listener) }
        let lifecycle = try activationLifecycle(fixture, manifestURLs: hangingManifestURLs(listener), http: HTTPClientOptions(allowInsecureLocalhost: true), refreshAge: 0, budget: 1)
        let started = Date()
        let output = try lifecycle.activate()
        let elapsed = Date().timeIntervalSince(started)
        requireTrue(elapsed < 4, "activation took \(elapsed) s")
        requireEqual(output.result, "discarded")
        let finalState = try StateStore.loadState(layout: layout)
        requireTrue(finalState.lastNetworkCheckAt != nil)
    }

    @Test
    func activationRefreshObeysTheOneHourRule() async throws {
        let fixture = try makeEndToEndFixture(name: "activation-hour")
        defer { fixture.server.stop() }
        let layout = try await stageAndCache(fixture) { try $0.manifestData(serial: 2_026_112_603, holds: [14]) }
        var state = try StateStore.loadState(layout: layout)
        state.lastNetworkCheckAt = Date().addingTimeInterval(-600)
        try StateStore.saveState(state, layout: layout)
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        requireTrue(listener >= 0)
        defer { close(listener) }
        let lifecycle = try activationLifecycle(fixture, manifestURLs: hangingManifestURLs(listener), http: HTTPClientOptions(allowInsecureLocalhost: true), refreshAge: 0, budget: 30)
        let started = Date()
        let output = try lifecycle.activate()
        requireTrue(Date().timeIntervalSince(started) < 2, "a refresh within one hour of the last network check must not touch the network")
        requireEqual(output.result, "discarded")
    }

    @Test
    func cancelledDownloadKeepsTransactionAndNextCheckResumes() async throws {
        let fixture = try makeEndToEndFixture(name: "cancel-resume")
        defer { fixture.server.stop() }
        let flag = CancellationFlag()
        let coordinator = fixture.coordinator()
        coordinator.options.isCancelled = { flag.isCancelled }
        coordinator.options.http.isCancelled = { flag.isCancelled }
        coordinator.eventEmitter = UpdateEventEmitter { line in
            if line.contains("\"event\":\"download_started\"") {
                flag.cancel()
            }
        }

        let cancelled = try await coordinator.check(manual: true)
        requireEqual(cancelled.result, "cancelled")
        requireEqual(cancelled.ok, false)
        var status = try fixture.coordinator().status()
        requireEqual(status.state, "idle")
        requireTrue(status.transaction != nil)

        let resumed = try await fixture.coordinator().check(manual: true)
        requireEqual(resumed.result, "staged")
        status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
    }
}
