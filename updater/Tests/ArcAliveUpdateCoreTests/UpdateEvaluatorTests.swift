import XCTest
@testable import ArcAliveUpdateCore

final class UpdateEvaluatorTests: XCTestCase {
    func testRolloutBucketVectorsAreDeterministic() {
        XCTAssertEqual(Rollout.bucket(installID: TestVectors.installID, releaseID: TestVectors.releaseID), 59)
        XCTAssertEqual(Rollout.bucket(installID: "install-a", releaseID: "release-a"), 46)
        XCTAssertEqual(Rollout.bucket(installID: "install-a", releaseID: "release-b"), 11)
        XCTAssertEqual(
            Rollout.bucket(installID: TestVectors.installID, releaseID: TestVectors.releaseID),
            Rollout.bucket(installID: TestVectors.installID, releaseID: TestVectors.releaseID)
        )
    }

    func testValidUpdateIsOffered() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload())
        guard case .update(let candidate) = decision else {
            return XCTFail("expected update, got \(decision)")
        }
        XCTAssertEqual(candidate.engine.serial, TestVectors.engineSerial)
        XCTAssertEqual(candidate.runtime.serial, TestVectors.runtimeSerial)
        XCTAssertEqual(candidate.rolloutBucket, 59)
    }

    func testWrongChannelIsRejected() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload(channel: "beta"))
        XCTAssertEqual(decision, .noUpdate(.channelMismatch(expected: "stable", actual: "beta")))
    }

    func testEngineSerialDowngradeIsRejected() throws {
        let older = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            releaseEngine: 2_026_111_901,
            engines: [older]
        )
        let decision = try evaluate(manifest: manifest)
        XCTAssertEqual(
            decision,
            .noUpdate(.engineDowngrade(installed: 2_026_112_000, candidate: 2_026_111_901))
        )
    }

    func testChromiumDowngradeIsRejectedEvenWhenSerialIncreases() throws {
        let engine = TestVectors.engine(chromium: "158.0.9000.1")
        let manifest = TestVectors.manifestPayload(engines: [engine])
        let decision = try evaluate(manifest: manifest)
        XCTAssertEqual(
            decision,
            .noUpdate(.chromiumDowngrade(installed: "159.0.8000.0", candidate: "158.0.9000.1"))
        )
    }

    func testRuntimeDowngradeIsRejected() throws {
        let runtime = TestVectors.runtime(serial: 12)
        let manifest = TestVectors.manifestPayload(releaseRuntime: 12, runtimes: [runtime])
        let decision = try evaluate(manifest: manifest)
        XCTAssertEqual(decision, .noUpdate(.runtimeDowngrade(installed: 13, candidate: 12)))
    }

    func testRuntimeOnlyUpdateWithSameEngineIsAllowed() throws {
        let context = clientContext(installedEngineSerial: TestVectors.engineSerial, installedRuntimeSerial: 13)
        let decision = try evaluate(manifest: TestVectors.manifestPayload(), context: context)
        guard case .update(let candidate) = decision else {
            return XCTFail("expected runtime-only update, got \(decision)")
        }
        XCTAssertEqual(candidate.engine.serial, TestVectors.engineSerial)
        XCTAssertEqual(candidate.runtime.serial, 14)
    }

    func testAlreadyCurrentIsReported() throws {
        let context = clientContext(installedEngineSerial: TestVectors.engineSerial, installedRuntimeSerial: 14)
        let decision = try evaluate(manifest: TestVectors.manifestPayload(), context: context)
        XCTAssertEqual(decision, .noUpdate(.alreadyCurrent))
    }

    func testRolloutBoundaryIsDeterministicAndManualCheckIgnoresIt() throws {
        let automatic = clientContext(checkKind: .automatic)
        let excluded = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 59),
            context: automatic
        )
        XCTAssertEqual(excluded, .noUpdate(.outsideRollout(bucket: 59, percent: 59)))

        let included = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 60),
            context: automatic
        )
        guard case .update = included else {
            return XCTFail("expected rollout inclusion, got \(included)")
        }

        let manualAtZero = try evaluate(
            manifest: TestVectors.manifestPayload(rolloutPercent: 0),
            context: clientContext(checkKind: .manual)
        )
        guard case .update = manualAtZero else {
            return XCTFail("expected manual update at zero rollout, got \(manualAtZero)")
        }
    }

    func testHeldEngineSerialIsRejected() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload(holds: [TestVectors.engineSerial]))
        XCTAssertEqual(decision, .noUpdate(.held(serial: TestVectors.engineSerial)))
    }

    func testHeldRuntimeSerialIsRejected() throws {
        let decision = try evaluate(manifest: TestVectors.manifestPayload(holds: [TestVectors.runtimeSerial]))
        XCTAssertEqual(decision, .noUpdate(.held(serial: TestVectors.runtimeSerial)))
    }

    func testUnsupportedArchitectureIsRejected() throws {
        let engine = TestVectors.engine(architectures: ["x86_64"])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        XCTAssertEqual(decision, .noUpdate(.unsupportedArchitecture(required: ["x86_64"], actual: "arm64")))
    }

    func testTooOldMacOSIsRejected() throws {
        let engine = TestVectors.engine(minimumMacOS: "15.0")
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        XCTAssertEqual(decision, .noUpdate(.macOSVersionTooOld(required: "15.0", actual: "14.2")))
    }

    func testUnsupportedShellFormatIsRejected() throws {
        let engine = TestVectors.engine(shellFormats: [3])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        XCTAssertEqual(decision, .noUpdate(.unsupportedShellFormat(required: [3], actual: 2)))
    }

    func testUnsupportedArcBuildIsRejected() throws {
        let engine = TestVectors.engine(arcBuilds: [1])
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        XCTAssertEqual(decision, .noUpdate(.unsupportedArcBuild(required: [1], actual: 91540)))
    }

    func testEngineRuntimeRequirementMustBeMetByTargetRuntime() throws {
        let engine = TestVectors.engine(runtimeMinimum: 15)
        let decision = try evaluate(manifest: TestVectors.manifestPayload(engines: [engine]))
        XCTAssertEqual(decision, .noUpdate(.runtimeRequirementNotMet(required: 15, actual: 14)))
    }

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
            return XCTFail("expected rollback, got \(decision)")
        }
        XCTAssertEqual(candidate.from.serial, 2_026_112_601)
        XCTAssertEqual(candidate.to.serial, 2_026_111_901)
    }

    func testRollbackWithoutOnDiskTargetIsRejected() throws {
        let current = TestVectors.engine(serial: 2_026_112_601, sameProfileAs: [2_026_111_901])
        let previous = TestVectors.engine(serial: 2_026_111_901)
        let manifest = TestVectors.manifestPayload(
            engines: [current, previous],
            rollback: ["from": 2_026_112_601, "to": 2_026_111_901]
        )
        let context = clientContext(installedEngineSerial: 2_026_112_601)
        let decision = try evaluate(manifest: manifest, context: context)
        XCTAssertEqual(decision, .noUpdate(.rollbackTargetMissing(serial: 2_026_111_901)))
    }

    func testRollbackWithoutSameProfileAssertionIsRejected() throws {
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
        XCTAssertEqual(
            decision,
            .noUpdate(.rollbackNotProfileCompatible(from: 2_026_112_601, to: 2_026_111_901))
        )
    }

    private func evaluate(
        manifest: [String: Any],
        context: ClientContext? = nil
    ) throws -> UpdateDecision {
        let keys = try TestKeys.load()
        let envelope = try TestVectors.signedEnvelope(keys: keys, manifestPayload: manifest)
        let verified = try ManifestVerifier().verify(
            envelopeData: envelope,
            context: VerificationContext(now: TestVectors.now())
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
