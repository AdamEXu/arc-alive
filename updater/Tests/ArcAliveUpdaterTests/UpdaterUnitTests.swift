import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

@Suite struct UpdaterUnitTests {
    @Test
    func httpsRequiredExceptExplicitLocalhostOverride() throws {
        requireNoThrow(try HTTPClient.validatedURL("https://arc.axu.dev/v1/stable.json", allowInsecureLocalhost: false))
        requireThrows(try HTTPClient.validatedURL("http://arc.axu.dev/v1/stable.json", allowInsecureLocalhost: false))
        requireThrows(try HTTPClient.validatedURL("http://example.com/asset.zip", allowInsecureLocalhost: true))
        requireNoThrow(try HTTPClient.validatedURL("http://127.0.0.1:8080/asset.zip", allowInsecureLocalhost: true))
        requireNoThrow(try HTTPClient.validatedURL("http://localhost:8080/stable.json", allowInsecureLocalhost: true))
        requireThrows(try HTTPClient.validatedURL("http://localhost:8080/stable.json", allowInsecureLocalhost: false))
    }

    @Test
    func githubAPIHostIsAlwaysRejected() {
        requireThrows(try HTTPClient.validatedURL("https://api.github.com/repos/example/example/releases", allowInsecureLocalhost: true)) { error in
            requireEqual(String(describing: error), String(describing: UpdaterError.forbiddenHost("api.github.com")))
        }
    }

    @Test
    func externalFrameworkCapabilityMarkerIsRequired() throws {
        let root = try makeTempDirectory("capability-marker")
        let framework = root.appendingPathComponent("ArcCore.framework", isDirectory: true)
        let resources = framework.appendingPathComponent("Versions/A/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist = resources.appendingPathComponent("Info.plist")
        func write(_ value: Any) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: ["ArcAliveExternalFramework": value], format: .xml, options: 0)
            try data.write(to: plist)
        }
        requireTrue(!ArtifactVerifier.supportsExternalFrameworks(framework))
        try write(true)
        requireTrue(ArtifactVerifier.supportsExternalFrameworks(framework))
        try write(1)
        requireTrue(ArtifactVerifier.supportsExternalFrameworks(framework))
        try write(0)
        requireTrue(!ArtifactVerifier.supportsExternalFrameworks(framework))
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(to: plist)
        requireTrue(!ArtifactVerifier.supportsExternalFrameworks(framework))
    }

    @Test
    func signedManifestURLsKeepCompiledInEndpointsAsFinalFallback() throws {
        let merged = UpdaterOptions.appendingCompiledInManifestURLs(
            to: ["https://updates.example.com/stable.json", "https://arc.axu.dev/update/v1/stable.json"],
            channel: "stable"
        )
        requireEqual(merged, [
            "https://updates.example.com/stable.json",
            "https://arc.axu.dev/update/v1/stable.json",
            "https://raw.githubusercontent.com/AdamEXu/arc-alive/pages/update/v1/stable.json"
        ])
        requireEqual(UpdateEndpoints.defaultReleaseNotesURL.absoluteString, "https://arc.axu.dev/release-notes/")
    }

    @Test
    func stateRoundTripsPerChannelHighWaterMarks() throws {
        let root = try makeTempDirectory("state-roundtrip")
        let layout = StoreLayout(root: root)
        var state = UpdateState()
        state.phase = .staged
        state.stagedGeneration = 7
        state.channels["stable"] = ChannelTrustState(highestManifestSerial: 12, highestDelegationVersion: 3)
        state.channels["beta"] = ChannelTrustState(highestManifestSerial: 30, highestDelegationVersion: 3)
        state.engineLoadCrashAttempts = ["2026112601": 2]
        state.refusedAssetHashes = ["2026112701": ["abc"]]
        state.sha256MismatchAttempts = ["2026112701": ["abc": 2]]
        state.quarantinedEngineSerials = [2_026_112_601]
        try StateStore.saveState(state, layout: layout)
        let loaded = try StateStore.loadState(layout: layout)
        requireEqual(loaded.channels["stable"]?.highestManifestSerial, 12)
        requireEqual(loaded.channels["beta"]?.highestManifestSerial, 30)
        requireEqual(loaded.stagedGeneration, 7)
        requireEqual(loaded.engineLoadCrashAttempts["2026112601"], 2)
        requireEqual(loaded.refusedAssetHashes["2026112701"], ["abc"])
        requireEqual(loaded.sha256MismatchAttempts["2026112701"]?["abc"], 2)
        requireEqual(loaded.quarantinedEngineSerials, [2_026_112_601])
    }

    @Test
    func statusIsMachineReadableWhenEncoded() throws {
        let root = try makeTempDirectory("status-json")
        try seedStore(root: root)
        let coordinator = UpdateCoordinator(storeRoot: root)
        let status = try coordinator.status()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let object = try JSONSerialization.jsonObject(with: encoder.encode(status)) as? [String: Any]
        requireEqual(object?["schema"] as? Int, 1)
        requireEqual(object?["state"] as? String, "idle")
        requireEqual(object?["installed_engine_serial"] as? UInt64, 1_000)
    }

    @Test
    func atomicWriteReplacesExistingState() throws {
        let root = try makeTempDirectory("atomic")
        let file = root.appendingPathComponent("value.json")
        try AtomicFileWriter.write(Data("{\"one\":1}".utf8), to: file)
        try AtomicFileWriter.write(Data("{\"two\":2}".utf8), to: file)
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        requireEqual(text, "{\"two\":2}")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_TEST_ALLOW_KEYCHAIN_SEARCH_LIST"] == "1"))
    func signedEnginePassesProductionSignatureVerification() async throws {
        let fixture = try makeEndToEndFixture(name: "signed-accept")
        defer { fixture.server.stop() }
        requireTrue(fixture.engine.isCodeSigned)
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "staged")
    }

    @Test
    func unsignedEngineFailsProductionSignatureVerification() async throws {
        let fixture = try makeEndToEndFixture(name: "unsigned-reject")
        defer { fixture.server.stop() }
        let unsignedRoot = try makeTempDirectory("unsigned-engine")
        let engineFixture = try FixtureFactory.createEngineFixture(in: unsignedRoot)
        if engineFixture.isCodeSigned {
            try requireProcess("/usr/bin/codesign", ["--remove-signature", engineFixture.framework.path])
        }
        let payload = unsignedRoot.appendingPathComponent("unsigned-payload", isDirectory: true)
        try FileManager.default.copyItem(at: engineFixture.framework, to: payload)
        let unsignedAsset = try FixtureFactory.packagePayload(payload: payload, into: fixture.serverRoot, name: "engine.zip", certificateSHA1: engineFixture.certificateSHA1)
        _ = unsignedAsset
        let runtimeAsset = fixture.runtimeAsset
        let engineJSON = ManifestFactory.asset(
            urls: [fixture.server.url("engine.zip")],
            size: unsignedAsset.size,
            sha256: unsignedAsset.sha256,
            unpackedSize: unsignedAsset.unpackedSize,
            treeSHA256: unsignedAsset.treeSHA256,
            certificateSHA1: unsignedAsset.certificateSHA1
        )
        let runtimeJSON = ManifestFactory.asset(
            urls: [fixture.server.url("runtime.zip")],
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
            engines: [ManifestFactory.engine(serial: 2_026_112_601, chromium: "159.0.8154.34", asset: engineJSON)],
            runtimes: [ManifestFactory.runtime(serial: 14, asset: runtimeJSON)]
        )
        try fixture.writeManifest(ManifestFactory.signedEnvelope(keys: fixture.keys, manifest: manifest))
        var verificationTools = fixture.tools
        verificationTools.verifyCodeSignatures = true
        let coordinator = makeCoordinator(store: fixture.store, manifestURL: fixture.manifestURL, keys: fixture.keys, tools: verificationTools)
        do {
            _ = try await coordinator.check(manual: true)
            Issue.record("unsigned engine should fail verification")
        } catch {
            requireTrue(String(describing: error).contains("codesign") || String(describing: error).contains("failed"), "unexpected error \(error)")
        }
    }

    @Test
    func cliTestBuildAcceptsExplicitTestTrustAnchorsAndValidationOverrides() throws {
        let root = try makeTempDirectory("cli-test-options")
        try seedStore(root: root)
        let executable = Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("arc-alive-update")
        guard let keys = Bundle.module.url(forResource: "test-only-ed25519-keys", withExtension: "json", subdirectory: "Fixtures") else {
            Issue.record("missing test key fixture")
            return
        }
        let result = try runProcess(executable.path, [
            "status", "--json", "--store", root.path,
            "--allow-insecure-localhost",
            "--test-root-keys", keys.path,
            "--test-skip-dlopen",
            "--test-skip-signature-verification",
            "--test-skip-engine-compatibility"
        ])
        requireEqual(result.status, 0)
        let object = try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
        requireEqual(object?["schema"] as? Int, 1)
    }

    @Test
    func cliStatusPrintsMachineReadableJSON() throws {
        let root = try makeTempDirectory("cli-status")
        try seedStore(root: root)
        let executable = Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("arc-alive-update")
        requireTrue(FileManager.default.isExecutableFile(atPath: executable.path), "missing CLI at \(executable.path)")
        let result = try runProcess(executable.path, ["status", "--json", "--store", root.path])
        requireEqual(result.status, 0)
        let object = try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
        requireEqual(object?["schema"] as? Int, 1)
        requireEqual(object?["state"] as? String, "idle")
        requireEqual((object?["installed_engine_serial"] as? NSNumber)?.uint64Value, 1_000)
    }
}
