import Darwin
import Foundation
import Testing
@testable import ArcAliveUpdater

struct LifecycleFixture {
    let root: URL
    let store: URL
    let profile: URL
    let support: URL
    let userStateFile: URL
    let backupRoot: URL

    var layout: StoreLayout { StoreLayout(root: store) }

    func lifecycle(openArc: (() throws -> Void)? = nil, processExists: ((Int32) -> Bool)? = nil) -> UpdateLifecycle {
        UpdateLifecycle(storeRoot: store, options: LifecycleOptions(
            profileDirectory: profile,
            userStateFile: userStateFile,
            backupRoot: backupRoot,
            relaunchTimeout: 0.7,
            pollInterval: 0.01,
            openArc: openArc,
            processExists: processExists
        ))
    }
}

func makeLifecycleFixture(name: String, targetCapable: Bool = true) throws -> LifecycleFixture {
    let root = try makeTempDirectory(name)
    let store = root.appendingPathComponent("Store", isDirectory: true)
    let layout = StoreLayout(root: store)
    for directory in [layout.root, layout.generationsDirectory, layout.enginesDirectory, layout.runtimesDirectory] {
        try StoreValidator.createDirectory(directory)
    }
    try StoreValidator.createDirectory(layout.stagingDirectory, mode: 0o700)
    for serial in [UInt64(1000), UInt64(1001)] {
        let framework = layout.engineDirectory(serial: serial).appendingPathComponent("ArcCore.framework/Versions/A/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        let capable = serial == 1000 ? true : targetCapable
        let plist: [String: Any] = ["ArcAliveExternalFramework": capable]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: framework.appendingPathComponent("Info.plist"))
        try Data("engine".utf8).write(to: framework.deletingLastPathComponent().appendingPathComponent("ArcCore"))
    }
    for serial in [UInt64(13), UInt64(14)] {
        try FileManager.default.createDirectory(at: layout.runtimeDirectory(serial: serial), withIntermediateDirectories: true)
        try Data("runtime".utf8).write(to: layout.runtimeDirectory(serial: serial).appendingPathComponent("runtime.txt"))
    }
    for generation in [1, 2] {
        let engine: UInt64 = generation == 1 ? 1000 : 1001
        let runtime: UInt64 = generation == 1 ? 13 : 14
        let directory = layout.generationDirectory(generation)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileUtilities.replaceSymlink(at: directory.appendingPathComponent("ArcCore.framework"), target: "../../Engines.noindex/\(engine)/ArcCore.framework")
        try FileUtilities.replaceSymlink(at: directory.appendingPathComponent("Runtime"), target: "../../Runtimes/\(runtime)")
        try StateStore.saveGenerationMetadata(GenerationMetadata(
            engineSerial: engine,
            engineName: "engine-\(engine)",
            engineChromium: "159.0.0.0",
            runtimeSerial: runtime,
            runtimeVersion: "1.\(runtime).0",
            releaseID: generation == 1 ? "old" : "new",
            releaseBuild: engine,
            releaseTitle: generation == 1 ? "Old" : "New",
            critical: false,
            createdAt: Date()
        ), at: directory.appendingPathComponent("generation.json"))
    }
    try FileUtilities.replaceSymlink(at: layout.activeLink, target: "Generations/1")
    try StateStore.saveMetadata(StoreMetadata(ownerUID: getuid(), installID: UUID().uuidString.lowercased(), shellFormat: 2, arcBuild: 91_540), layout: layout)
    try AtomicFileWriter.write(Data(), to: layout.runLockFile)

    let profile = root.appendingPathComponent("Profile", isDirectory: true)
    try FileManager.default.createDirectory(at: profile.appendingPathComponent("Default/Network"), withIntermediateDirectories: true)
    try Data("web-data-v1".utf8).write(to: profile.appendingPathComponent("Default/Web Data"))
    try Data("local-state".utf8).write(to: profile.appendingPathComponent("Local State"))
    let support = root.appendingPathComponent("Support", isDirectory: true)
    let fixture = LifecycleFixture(
        root: root,
        store: store,
        profile: profile,
        support: support,
        userStateFile: support.appendingPathComponent("user-state.json"),
        backupRoot: support.appendingPathComponent("Profile Backups", isDirectory: true)
    )
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    return fixture
}

func stageGenerationTwo(fixture: LifecycleFixture) throws {
    var state = UpdateState()
    state.phase = .staged
    state.stagedGeneration = 2
    state.stagedReleaseID = "new"
    try StateStore.saveState(state, layout: fixture.layout)
}

func activateFixture(_ fixture: LifecycleFixture) throws -> UpdateLifecycle {
    try stageGenerationTwo(fixture: fixture)
    let lifecycle = fixture.lifecycle()
    let output = try lifecycle.activate()
    requireEqual(output.result, "activated")
    return lifecycle
}

@Suite(.serialized) struct UpdateLifecycleTests {
    @Test
    func activationSwitchesActiveAndEntersProbation() throws {
        let fixture = try makeLifecycleFixture(name: "u5-activate")
        try stageGenerationTwo(fixture: fixture)
        let output = try fixture.lifecycle().activate()
        requireEqual(output.result, "activated")
        try requireActive(fixture.layout, "Generations/2")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.stagedGeneration, nil)
        requireEqual(state.previousGeneration, 1)
        requireEqual(state.activation?.fromGeneration, 1)
        requireEqual(state.activation?.toGeneration, 2)
    }

    @Test
    func activationIsDeferredWhileSharedRunLockIsHeld() throws {
        let fixture = try makeLifecycleFixture(name: "u5-lock")
        try stageGenerationTwo(fixture: fixture)
        let shared = try RunLock(layout: fixture.layout, mode: .shared)
        defer { _ = shared }
        let output = try fixture.lifecycle().activate()
        requireEqual(output.result, "deferred")
        try requireActive(fixture.layout, "Generations/1")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .staged)
        requireEqual(state.stagedGeneration, 2)
    }

    @Test
    func activationRefusesGenerationWithoutExternalFrameworkCapability() throws {
        let fixture = try makeLifecycleFixture(name: "u5-capability", targetCapable: false)
        try stageGenerationTwo(fixture: fixture)
        requireThrows(try fixture.lifecycle().activate()) { error in
            requireTrue(String(describing: error).contains("ArcAliveExternalFramework"))
        }
        try requireActive(fixture.layout, "Generations/1")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .staged)
        requireEqual(state.stagedGeneration, 2)
    }

    @Test
    func crashBeforeActivationRenameRecoversThroughStaged() throws {
        let fixture = try makeLifecycleFixture(name: "u5-crash-before-activation")
        try stageGenerationTwo(fixture: fixture)
        let crashing = fixture.lifecycle()
        crashing.crashFaultPoint = .beforeActivationRename
        requireThrows(try crashing.activate())
        var state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .activating)
        try requireActive(fixture.layout, "Generations/1")
        let output = try fixture.lifecycle().activate()
        requireEqual(output.result, "activated")
        state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
    }

    @Test
    func crashAfterActivationRenameRecoversDirectlyToProbation() throws {
        let fixture = try makeLifecycleFixture(name: "u5-crash-after-activation")
        try stageGenerationTwo(fixture: fixture)
        let crashing = fixture.lifecycle()
        crashing.crashFaultPoint = .afterActivationRename
        requireThrows(try crashing.activate())
        try requireActive(fixture.layout, "Generations/2")
        var state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .activating)
        let output = try fixture.lifecycle().activate()
        requireEqual(output.result, "activated")
        requireEqual(output.reason, "recovered")
        state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.stagedGeneration, nil)
    }

    @Test
    func profileBackupIsCreatedAndDeletedAtCommit() throws {
        let fixture = try makeLifecycleFixture(name: "u5-backup-commit")
        let lifecycle = try activateFixture(fixture)
        let backup = try lifecycle.backupProfile()
        requireEqual(backup.result, "created")
        let backupPath = try XCTUnwrapWithIssue(backup.backupPath)
        requireTrue(FileManager.default.fileExists(atPath: backupPath))
        requireTrue(FileManager.default.fileExists(atPath: URL(fileURLWithPath: backupPath).appendingPathComponent("Default/Web Data").path))
        let userState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(userState.lastEngineSerial, 1001)

        let commit = try lifecycle.commit()
        requireEqual(commit.result, "committed")
        requireTrue(!FileManager.default.fileExists(atPath: backupPath))
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .idle)
        requireEqual(state.previousGeneration, 1)
    }


    @Test
    func runtimeOnlyActivationNeedsNoProfileBackup() throws {
        let fixture = try makeLifecycleFixture(name: "u5-runtime-only")
        try stageGenerationTwo(fixture: fixture)
        let lifecycle = fixture.lifecycle()
        let output = try lifecycle.activate()
        requireEqual(output.result, "activated")
        var state = try StateStore.loadState(layout: fixture.layout)
        if var activation = state.activation {
            activation.fromEngineSerial = activation.toEngineSerial
            activation.fromRuntimeSerial = 13
            state.activation = activation
        }
        try StateStore.saveState(state, layout: fixture.layout)
        let backup = try lifecycle.backupProfile()
        requireEqual(backup.result, "not_needed")
        requireEqual(backup.reason, "runtime_only")
        requireTrue(!FileManager.default.fileExists(atPath: fixture.backupRoot.path))
    }

    @Test
    func rollbackRestoresOnlyAfterMigrationSensitiveProfileChange() throws {
        let fixture = try makeLifecycleFixture(name: "u5-rollback-restore")
        let lifecycle = try activateFixture(fixture)
        _ = try lifecycle.backupProfile()
        let webData = fixture.profile.appendingPathComponent("Default/Web Data")
        try Data("migrated".utf8).write(to: webData, options: .atomic)

        let output = try lifecycle.rollback()
        requireEqual(output.result, "rolled_back")
        try requireActive(fixture.layout, "Generations/1")
        try requireFileString(webData, "web-data-v1")
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        requireTrue(names.contains { $0.hasPrefix("Arc profile from failed update ") })
        let userState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(userState.pendingNotice?.kind, "rollback")
        requireEqual(userState.lastEngineSerial, 1000)
        requireEqual(userState.profileBackup, nil)
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .idle)
        requireTrue(state.quarantinedEngineSerials.contains(1001))
        requireTrue(state.quarantinedRuntimeSerials.contains(14))
    }

    @Test
    func rollbackDoesNotRestoreWhenOnlyUnrelatedProfileFilesChanged() throws {
        let fixture = try makeLifecycleFixture(name: "u5-rollback-unrelated")
        let lifecycle = try activateFixture(fixture)
        let backup = try lifecycle.backupProfile()
        let backupPath = try XCTUnwrapWithIssue(backup.backupPath)
        try Data("ordinary write".utf8).write(to: fixture.profile.appendingPathComponent("ordinary.log"))

        let output = try lifecycle.rollback()
        requireEqual(output.result, "rolled_back")
        try requireFileString(fixture.profile.appendingPathComponent("ordinary.log"), "ordinary write")
        requireTrue(!FileManager.default.fileExists(atPath: backupPath))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        requireTrue(!names.contains { $0.hasPrefix("Arc profile from failed update ") })
    }

    @Test
    func interruptedRollbackResumesAndCompletesRestore() throws {
        let fixture = try makeLifecycleFixture(name: "u5-interrupted-rollback")
        let crashing = try activateFixture(fixture)
        _ = try crashing.backupProfile()
        try Data("migrated".utf8).write(to: fixture.profile.appendingPathComponent("Default/Web Data"), options: .atomic)
        crashing.crashFaultPoint = .afterProfileMovedAside
        requireThrows(try crashing.rollback())
        requireTrue(!FileManager.default.fileExists(atPath: fixture.profile.path))
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .rollingBack)

        let output = try fixture.lifecycle().rollback()
        requireEqual(output.result, "rolled_back")
        try requireFileString(fixture.profile.appendingPathComponent("Default/Web Data"), "web-data-v1")
        try requireActive(fixture.layout, "Generations/1")
    }

    @Test
    func superviseRelaunchesFirstCrashAndRollsBackSecond() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise")
        _ = try activateFixture(fixture)
        var opens = 0
        let lifecycle = fixture.lifecycle(openArc: { opens += 1 }, processExists: { _ in false })
        let first = try lifecycle.supervise(pid: 123)
        requireEqual(first.result, "relaunched")
        requireEqual(opens, 1)
        var state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.activation?.launchCrashes, 1)

        let second = try lifecycle.supervise(pid: 124)
        requireEqual(second.result, "rolled_back")
        requireEqual(opens, 2)
        state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .idle)
        try requireActive(fixture.layout, "Generations/1")
    }

    @Test
    func superviseTreatsCleanExitAsContinuingProbation() throws {
        let fixture = try makeLifecycleFixture(name: "u5-clean-exit")
        _ = try activateFixture(fixture)
        var userState = UserState()
        userState.cleanExit = true
        try UserStateStore.save(userState, to: fixture.userStateFile)
        let output = try fixture.lifecycle(processExists: { _ in false }).supervise(pid: 123)
        requireEqual(output.result, "clean_exit")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.activation?.launchCrashes, 0)
        let cleanExitState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(cleanExitState.cleanExit, false)
    }

    @Test
    func cleanupPrunesOnlyUnreferencedStoreContent() throws {
        let fixture = try makeLifecycleFixture(name: "u5-cleanup")
        _ = try activateFixture(fixture)
        _ = try fixture.lifecycle().commit()
        let layout = fixture.layout
        let oldEngine = layout.engineDirectory(serial: 999)
        let oldRuntime = layout.runtimeDirectory(serial: 12)
        let oldGeneration = layout.generationDirectory(3)
        try FileManager.default.createDirectory(at: oldEngine, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oldRuntime, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oldGeneration, withIntermediateDirectories: true)
        try StateStore.saveGenerationMetadata(GenerationMetadata(engineSerial: 999, engineName: "old", engineChromium: "158", runtimeSerial: 12, runtimeVersion: "1.2", createdAt: Date()), at: oldGeneration.appendingPathComponent("generation.json"))

        let output = try fixture.lifecycle().cleanup()
        requireEqual(output.result, "cleaned")
        requireTrue(!FileManager.default.fileExists(atPath: oldGeneration.path))
        requireTrue(!FileManager.default.fileExists(atPath: oldEngine.path))
        requireTrue(!FileManager.default.fileExists(atPath: oldRuntime.path))
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(1).path))
        requireTrue(FileManager.default.fileExists(atPath: layout.generationDirectory(2).path))
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 1000).path))
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 1001).path))
    }

    @Test
    func cleanupRefusesSymlinkedGenerationWithoutTouchingTarget() throws {
        let fixture = try makeLifecycleFixture(name: "u5-cleanup-symlink")
        let victim = fixture.root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: victim.appendingPathComponent("precious"))
        try FileManager.default.createSymbolicLink(atPath: fixture.layout.generationDirectory(9).path, withDestinationPath: victim.path)
        requireThrows(try fixture.lifecycle().cleanup())
        requireTrue(FileManager.default.fileExists(atPath: victim.appendingPathComponent("precious").path))
    }

    @Test
    func relaunchTimesOutWithoutOpeningArc() throws {
        let fixture = try makeLifecycleFixture(name: "u5-relaunch-timeout")
        var opens = 0
        let lifecycle = fixture.lifecycle(openArc: { opens += 1 }, processExists: { _ in true })
        let output = try lifecycle.relaunch(waitPID: 123)
        requireEqual(output.result, "timed_out")
        requireEqual(opens, 0)
    }

    @Test
    func relaunchHasOneEffectiveWaiterAndWritesRequestTime() async throws {
        let fixture = try makeLifecycleFixture(name: "u5-relaunch-single")
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var alive = true
            var opens = 0
        }
        let shared = State()
        let lifecycle1 = fixture.lifecycle(openArc: {
            shared.lock.lock(); shared.opens += 1; shared.lock.unlock()
        }, processExists: { _ in
            shared.lock.lock(); let value = shared.alive; shared.lock.unlock(); return value
        })
        let lifecycle2 = fixture.lifecycle(openArc: {
            shared.lock.lock(); shared.opens += 1; shared.lock.unlock()
        }, processExists: { _ in
            shared.lock.lock(); let value = shared.alive; shared.lock.unlock(); return value
        })
        async let first = Task { try lifecycle1.relaunch(waitPID: 321) }.value
        try await Task.sleep(nanoseconds: 30_000_000)
        async let second = Task { try lifecycle2.relaunch(waitPID: 321) }.value
        try await Task.sleep(nanoseconds: 30_000_000)
        shared.lock.lock(); shared.alive = false; shared.lock.unlock()
        let firstOutput = try await first
        let secondOutput = try await second
        let results = [firstOutput.result, secondOutput.result].sorted()
        requireEqual(results, ["relaunched", "superseded"])
        shared.lock.lock(); let opens = shared.opens; shared.lock.unlock()
        requireEqual(opens, 1)
        let finalUserState = try UserStateStore.load(from: fixture.userStateFile)
        requireTrue(finalUserState.relaunchRequestedAt != nil)
    }
}


func requireActive(_ layout: StoreLayout, _ expected: String) throws {
    let actual = try FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
    requireEqual(actual, expected)
}

func requireFileString(_ url: URL, _ expected: String) throws {
    let data = try Data(contentsOf: url)
    requireEqual(String(decoding: data, as: UTF8.self), expected)
}

func XCTUnwrapWithIssue<T>(_ value: T?) throws -> T {
    guard let value else {
        Issue.record("expected a value")
        throw TestFailure(description: "expected a value")
    }
    return value
}
