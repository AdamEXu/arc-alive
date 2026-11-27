import Foundation
import Testing
@testable import ArcAliveUpdateCore

@Suite struct UpdateEvaluatorTests {
    @Test
    func testRolloutBucketVectorsAreDeterministic() {
        expectEqual(Rollout.bucket(installID: TestVectors.installID, releaseID: TestVectors.releaseID), 59)
        expectEqual(Rollout.bucket(installID: "install-a", releaseID: "release-a"), 46)
        expectEqual(Rollout.bucket(installID: "install-a", releaseID: "release-b"), 11)
        expectEqual(
            Rollout.bucket(installID: TestVectors.installID, releaseID: TestVectors.releaseID),
            Rollout.bucket(installID: TestVectors.installID, releaseID: TestVectors.releaseID)
        )
    }

    @Test
    func testValidUpdateIsOffered() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload())
        guard case .update(let candidate) = decision else {
            return recordFailure("expected update, got \(decision)")
        }
        expectEqual(candidate.engine.serial, TestVectors.engineSerial)
        expectEqual(candidate.runtime.serial, TestVectors.runtimeSerial)
        expectEqual(candidate.rolloutBucket, 59)
    }

    @Test
    func testWrongChannelIsRejected() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload(channel: "beta"))
        expectEqual(decision, .noUpdate(.channelMismatch(expected: "stable", actual: "beta")))
    }

    @Test
    func testEngineSerialDowngradeIsRejected() throws {
        let older = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            releaseEngine: 2_026_111_901,
            engines: [older]
        )
        let decision = try evaluate(manifest: manifest)
        expectEqual(
            decision,
            .noUpdate(.engineDowngrade(installed: 2_026_112_000, candidate: 2_026_111_901))
        )
    }

    @Test
    func testChromiumDowngradeIsRejectedEvenWhenSerialIncreases() throws {
        let engine = TestVectors.engine(chromium: "158.0.9000.1")
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let decision = try evaluate(manifest: manifest)
        expectEqual(
            decision,
            .noUpdate(.chromiumDowngrade(installed: "159.0.8000.0", candidate: "158.0.9000.1"))
        )
    }

    @Test
    func testRuntimeDowngradeIsRejected() throws {
        let runtime = TestVectors.runtime(serial: 12)
        let manifest = TestVectors.manifestPayload(releaseRuntime: 12, runtimes: [runtime])
        let decision = try evaluate(manifest: manifest)
        expectEqual(decision, .noUpdate(.runtimeDowngrade(installed: 13, candidate: 12)))
    }

    @Test
    func testRuntimeOnlyUpdateWithSameEngineIsAllowed() throws {
        let context = clientContext(installedEngineSerial: TestVectors.engineSerial, installedRuntimeSerial: 13)
        let decision = try evaluate(manifest: TestVectors.manifestPayload(), context: context)
        guard case .update(let candidate) = decision else {
            return recordFailure("expected runtime-only update, got \(decision)")
        }
        expectEqual(candidate.engine.serial, TestVectors.engineSerial)
        expectEqual(candidate.runtime.serial, 14)
    }

    @Test
    func testAlreadyCurrentIsReported() throws {
        let context = clientContext(installedEngineSerial: TestVectors.engineSerial, installedRuntimeSerial: 14)
        let decision = try evaluate(manifest: TestVectors.manifestPayload(), context: context)
        expectEqual(decision, .noUpdate(.alreadyCurrent))
    }

    @Test
    func testRolloutBoundaryIsDeterministicAndManualCheckIgnoresIt() throws {
        let automatic = clientContext(checkKind: .automatic)
        let excluded = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 59),
            context: automatic
        )
        expectEqual(excluded, .noUpdate(.outsideRollout(bucket: 59, percent: 59)))

        let included = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 60),
            context: automatic
        )
        guard case .update = included else {
            return recordFailure("expected rollout inclusion, got \(included)")
        }

        let manualAtZero = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 0),
            context: clientContext(checkKind: .manual)
        )
        guard case .update = manualAtZero else {
            return recordFailure("expected manual update at zero rollout, got \(manualAtZero)")
        }


        let manualRestricted = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 0, rolloutAppliesToManualChecks: true),
            context: clientContext(checkKind: .manual)
        )
        expectEqual(manualRestricted, .noUpdate(.outsideRollout(bucket: 59, percent: 0)))
    }

    @Test
    func testHeldEngineSerialIsRejected() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload(holds: [TestVectors.engineSerial]))
        expectEqual(decision, .noUpdate(.held(serial: TestVectors.engineSerial)))
    }

    @Test
    func testHeldRuntimeSerialIsRejected() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload(holds: [TestVectors.runtimeSerial]))
        expectEqual(decision, .noUpdate(.held(serial: TestVectors.runtimeSerial)))
    }

    @Test
    func testUnsupportedArchitectureIsRejected() throws {
        let engine = TestVectors.engine(architectures: ["x86_64"])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.unsupportedArchitecture(required: ["x86_64"], actual: "arm64")))
    }

    @Test
    func testTooOldMacOSIsRejected() throws {
        let engine = TestVectors.engine(minimumMacOS: "15.0")
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.macOSVersionTooOld(required: "15.0", actual: "14.2")))
    }

    @Test
    func testUnsupportedShellFormatIsRejected() throws {
        let engine = TestVectors.engine(shellFormats: [3])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.unsupportedShellFormat(required: [3], actual: 2)))
    }

    @Test
    func testUnsupportedArcBuildIsRejected() throws {
        let engine = TestVectors.engine(arcBuilds: [1])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.unsupportedArcBuild(required: [1], actual: 91540)))
    }

    @Test
    func testEngineRuntimeRequirementMustBeMetByTargetRuntime() throws {
        let engine = TestVectors.engine(runtimeMinimum: 15)
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.runtimeRequirementNotMet(required: 15, actual: 14)))
    }

    @Test
    func testAllowedRollbackUsesSameProfileAssertionAndOnDiskTarget() throws {
        let current = TestVectors.engine(serial: 2_026_112_601, sameProfileAs: [2_026_111_901])
        let previous = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            engines: [current, previous],
            rollback: ["from": 2_026_112_601, "to": 2_026_111_901]
        )
        let context = clientContext(
            installedEngineSerial: 2_026_112_601,
            onDiskEngineSerials: [2_026_111_901]
        )
        let decision = try evaluate(manifest: manifest, context: context)
        guard case .rollback(let candidate) = decision else {
            return recordFailure("expected rollback, got \(decision)")
        }
        expectEqual(candidate.from.serial, 2_026_112_601)
        expectEqual(candidate.to.serial, 2_026_111_901)
    }

    @Test
    func testRollbackWithoutOnDiskTargetFallsThroughToNormalReleaseRules() throws {
        let current = TestVectors.engine(serial: 2_026_112_601, sameProfileAs: [2_026_111_901])
        let previous = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            engines: [current, previous],
            rollback: ["from": 2_026_112_601, "to": 2_026_111_901]
        )
        let context = clientContext(installedEngineSerial: 2_026_112_601)
        let decision = try evaluate(manifest: manifest, context: context)
        guard case .update = decision else {
            return recordFailure("expected normal update after unusable rollback, got \(decision)")
        }
    }

    @Test
    func testRollbackWithoutSameProfileAssertionFallsThroughToNormalReleaseRules() throws {
        let current = TestVectors.engine(serial: 2_026_112_601)
        let previous = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            engines: [current, previous],
            rollback: ["from": 2_026_112_601, "to": 2_026_111_901]
        )
        let context = clientContext(
            installedEngineSerial: 2_026_112_601,
            onDiskEngineSerials: [2_026_111_901]
        )
        let decision = try evaluate(manifest: manifest, context: context)
        guard case .update = decision else {
            return recordFailure("expected normal update after disallowed rollback, got \(decision)")
        }
    }

    @Test
    func testRollbackSourceIsNotOfferedToClientsNotYetOnIt() throws {
        let current = TestVectors.engine(serial: 2_026_112_601, sameProfileAs: [2_026_111_901])
        let previous = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            engines: [current, previous],
            rollback: ["from": 2_026_112_601, "to": 2_026_111_901]
        )
        let decision = try evaluate(manifest: manifest, context: clientContext(installedEngineSerial: 2_026_111_901))
        expectEqual(decision, .noUpdate(.held(serial: 2_026_112_601)))
    }

    @Test
    func testUnknownTargetAssetFormatAndSignerKindYieldUnsupportedEntry() throws {
        var engine = TestVectors.engine()
        var asset = try requireUnwrapped(engine["asset"] as? [String: Any])
        var signer = try requireUnwrapped(asset["signer"] as? [String: Any])
        asset["format"] = "tar+zstd"
        signer["kind"] = "developer-id"
        asset["signer"] = signer
        engine["asset"] = asset

        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.unsupportedEntry))
    }

    @Test
    func testUnknownTargetArchitectureYieldsUnsupportedEntry() throws {
        let engine = TestVectors.engine(architectures: ["arm64", "riscv64"])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        expectEqual(decision, .noUpdate(.unsupportedEntry))
    }

    @Test
    func testUnknownRuntimeAssetFormatYieldsUnsupportedEntry() throws {
        var runtime = TestVectors.runtime()
        var asset = try requireUnwrapped(runtime["asset"] as? [String: Any])
        asset["format"] = "tar"
        runtime["asset"] = asset

        let decision = try evaluate(manifest: TestVectors.manifestPayload(runtimes: [runtime]))
        expectEqual(decision, .noUpdate(.unsupportedEntry))
    }

    @Test
    func testUnsupportedUnrelatedEntryDoesNotBlockSupportedRelease() throws {
        let current = TestVectors.engine()
        let unsupportedPrevious = TestVectors.engine(serial: TestVectors.previousEngineSerial, architectures: ["riscv64"])
        let manifest = TestVectors.manifestPayload(engines: [current, unsupportedPrevious])

        let decision = try evaluate(manifest: manifest)
        guard case .update = decision else {
            return recordFailure("expected update with unrelated unsupported entry, got \(decision)")
        }
    }

    @Test
    func testUnsupportedRollbackTargetIsSkipped() throws {
        let current = TestVectors.engine(serial: TestVectors.engineSerial, sameProfileAs: [TestVectors.previousEngineSerial])
        let previous = TestVectors.engine(serial: TestVectors.previousEngineSerial, architectures: ["riscv64"])
        let manifest = TestVectors.manifestPayload(
            engines: [current, previous],
            rollback: ["from": TestVectors.engineSerial, "to": TestVectors.previousEngineSerial]
        )
        let context = clientContext(
            installedEngineSerial: TestVectors.engineSerial,
            onDiskEngineSerials: [TestVectors.previousEngineSerial]
        )

        let decision = try evaluate(manifest: manifest, context: context)
        guard case .update = decision else {
            return recordFailure("expected normal update after unsupported rollback target, got \(decision)")
        }
    }

    private func evaluate(
        manifest: [String: Any],
        context: ClientContext? = nil
    ) throws -> UpdateDecision {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        let verified = try ManifestVerifier(rootKeys: TestOnlyRootKeys.all).verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now(), channel: manifest["channel"] as? String ?? "stable")
        )
        return UpdateEvaluator.evaluate(
            manifest: verified.manifest,
            context: context ?? clientContext()
        )
    }

    private func clientContext(
        installedEngineSerial: UInt64 = 2_026_112_000,
        installedRuntimeSerial: UInt64 = 13,
        checkKind: CheckKind = .automatic,
        onDiskEngineSerials: Set<UInt64> = []
    ) -> ClientContext {
        ClientContext(
            channel: "stable",
            installID: TestVectors.installID,
            checkKind: checkKind,
            installedEngineSerial: installedEngineSerial,
            installedEngineChromium: "159.0.8000.0",
            installedRuntimeSerial: installedRuntimeSerial,
            shellFormat: 2,
            arcBuild: 91540,
            architecture: "arm64",
            macOSVersion: "14.2",
            onDiskEngineSerials: onDiskEngineSerials
        )
    }
}
