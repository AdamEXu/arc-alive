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

    func lifecycle(openArc: (() throws -> Void)? = nil, processExists: ((Int32) -> Bool)? = nil, findArcProcess: ((Int32) -> Int32?)? = { _ in nil }) -> UpdateLifecycle {
        UpdateLifecycle(storeRoot: store, options: LifecycleOptions(
            profileDirectory: profile,
            userStateFile: userStateFile,
            backupRoot: backupRoot,
            arcApplication: root.appendingPathComponent("Test Applications/Arc.app", isDirectory: true),
            relaunchTimeout: 0.7,
            pollInterval: 0.01,
            openArc: openArc,
            processExists: processExists,
            findArcProcess: findArcProcess,
            relaunchAppearanceTimeout: 0.05,
            supervisorHandoffTimeout: 0.3,
            relaunchRetryDelays: [0.01, 0.02],
            relaunchRetryTimeout: 0.06
        ))
    }
}

func linkedApplicationsDirectory(root: URL) throws -> URL {
    let real = root.appendingPathComponent("Real Applications", isDirectory: true)
    let link = root.appendingPathComponent("Applications", isDirectory: true)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    return link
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
    try FileManager.default.createSymbolicLink(atPath: profile.appendingPathComponent("Default/profile-link").path, withDestinationPath: "Web Data")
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

func restoreGenerationTwoArtifacts(_ fixture: LifecycleFixture) throws {
    let framework = fixture.layout.engineDirectory(serial: 1001).appendingPathComponent("ArcCore.framework/Versions/A/Resources", isDirectory: true)
    try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
    let plist: [String: Any] = ["ArcAliveExternalFramework": true]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: framework.appendingPathComponent("Info.plist"))
    try Data("engine".utf8).write(to: framework.deletingLastPathComponent().appendingPathComponent("ArcCore"))
    try FileManager.default.createDirectory(at: fixture.layout.runtimeDirectory(serial: 14), withIntermediateDirectories: true)
    try Data("runtime".utf8).write(to: fixture.layout.runtimeDirectory(serial: 14).appendingPathComponent("runtime.txt"))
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
    func activationIsDeferredWhenAFullCopyBackupWouldNotFit() throws {
        let fixture = try makeLifecycleFixture(name: "u5-activate-low-space")
        try stageGenerationTwo(fixture: fixture)
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            cloneSupported: { _ in false },
            availableCapacity: { _ in 1024 }
        ))
        let output = try lifecycle.activate()
        requireEqual(output.result, "deferred")
        requireEqual(output.reason, "low_disk_space")
        try requireActive(fixture.layout, "Generations/1")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .staged)
        requireEqual(state.lastError, "low_disk_space")
        let userState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(userState.pendingNotice?.kind, "low_disk_space")
    }

    @Test
    func backupOutsideProbationIsNotTakenAndRecordsTheEngine() throws {
        let fixture = try makeLifecycleFixture(name: "u5-backup-idle")
        for phase in [HelperPhase.idle, .staged, .downloading] {
            var state = UpdateState()
            state.phase = phase
            if phase == .staged { state.stagedGeneration = 2 }
            try StateStore.saveState(state, layout: fixture.layout)
            try? FileManager.default.removeItem(at: fixture.userStateFile)
            let output = try fixture.lifecycle().backupProfile()
            requireEqual(output.result, "not_needed")
            requireEqual(output.reason, "not_in_probation")
            let userState = try UserStateStore.load(from: fixture.userStateFile)
            requireEqual(userState.lastEngineSerial, 1000)
        }
        requireTrue(!FileManager.default.fileExists(atPath: fixture.backupRoot.path))
    }

    @Test
    func activationWaitsForLeftoverHelpersStartedThroughTheShell() throws {
        let fixture = try makeLifecycleFixture(name: "u5-activate-leftovers")
        try stageGenerationTwo(fixture: fixture)
        let app = fixture.root.appendingPathComponent("Shell Arc.app", isDirectory: true)
        let helper = app.appendingPathComponent("Contents/Frameworks/ArcCore.framework/Helpers/Arc Helper")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: helper)
        let leftover = Process()
        leftover.executableURL = helper
        leftover.arguments = ["0.6"]
        try leftover.run()
        defer {
            if leftover.isRunning { leftover.terminate() }
            leftover.waitUntilExit()
        }
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            arcApplication: app
        ))
        let started = Date()
        let output = try lifecycle.activate()
        requireEqual(output.result, "activated")
        requireTrue(Date().timeIntervalSince(started) >= 0.4)
        requireTrue(!leftover.isRunning)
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
        let copiedLink = try FileManager.default.destinationOfSymbolicLink(atPath: URL(fileURLWithPath: backupPath).appendingPathComponent("Default/profile-link").path)
        requireEqual(copiedLink, "Web Data")
        let userState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(userState.lastEngineSerial, 1000)
        let repeated = try lifecycle.backupProfile()
        requireEqual(repeated.result, "present")

        let commit = try lifecycle.commit()
        requireEqual(commit.result, "committed")
        requireTrue(!FileManager.default.fileExists(atPath: backupPath))
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .idle)
        requireEqual(state.previousGeneration, 1)
        let committedUserState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(committedUserState.lastEngineSerial, 1001)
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
        let backups = (try? FileManager.default.contentsOfDirectory(atPath: fixture.backupRoot.path)) ?? []
        requireEqual(backups, [])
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
    func rollbackLogsQuarantineDecisions() throws {
        let fixture = try makeLifecycleFixture(name: "u5-rollback-quarantine-log")
        let lifecycle = try activateFixture(fixture)
        let log = fixture.root.appendingPathComponent("update.log")
        lifecycle.options.logger = UpdateLogger(file: log)
        _ = try lifecycle.backupProfile()
        try Data("migrated".utf8).write(to: fixture.profile.appendingPathComponent("Default/Web Data"), options: .atomic)
        let output = try lifecycle.rollback()
        requireEqual(output.result, "rolled_back")
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        requireTrue(text.contains("engine_quarantined"))
        requireTrue(text.contains("runtime_quarantined"))
        requireTrue(text.contains("reason=manual"))
    }

    @Test
    func rollbackRestoresArcUserDataAfterFirstRunRewrites() throws {
        let fixture = try makeLifecycleFixture(name: "u5-rollback-user-data")
        let userData = fixture.profile.appendingPathComponent("User Data", isDirectory: true)
        let defaultProfile = userData.appendingPathComponent("Default", isDirectory: true)
        let secondaryProfile = userData.appendingPathComponent("Profile 1", isDirectory: true)
        for profile in [defaultProfile, secondaryProfile] {
            try FileManager.default.createDirectory(at: profile.appendingPathComponent("Network", isDirectory: true), withIntermediateDirectories: true)
            for file in ["Preferences", "Secure Preferences", "Web Data", "History", "Login Data", "Cookies"] {
                try Data("\(profile.lastPathComponent)-\(file)-v1".utf8).write(to: profile.appendingPathComponent(file))
            }
            try Data("network-state-v1".utf8).write(to: profile.appendingPathComponent("Network/Network Persistent State"))
        }
        try Data("local-state-v1".utf8).write(to: userData.appendingPathComponent("Local State"))

        let lifecycle = try activateFixture(fixture)
        _ = try lifecycle.backupProfile()
        let backupState = try UserStateStore.load(from: fixture.userStateFile)
        let paths = Set(backupState.profileBackup?.fingerprint.entries.map(\.path) ?? [])
        requireTrue(paths.contains("User Data/Local State"))
        requireTrue(paths.contains("User Data/Default/Preferences"))
        requireTrue(paths.contains("User Data/Default/Network"))
        requireTrue(paths.contains("User Data/Profile 1/Preferences"))
        requireTrue(paths.contains("User Data/Profile 1/Network"))

        try Data("local-state-rewritten".utf8).write(to: userData.appendingPathComponent("Local State"), options: .atomic)
        try Data("preferences-rewritten".utf8).write(to: defaultProfile.appendingPathComponent("Preferences"), options: .atomic)
        let output = try lifecycle.rollback()
        requireEqual(output.result, "rolled_back")
        try requireFileString(userData.appendingPathComponent("Local State"), "local-state-v1")
        try requireFileString(defaultProfile.appendingPathComponent("Preferences"), "Default-Preferences-v1")
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        requireTrue(names.contains { $0.hasPrefix("Arc profile from failed update ") })
    }

    @Test
    func failedUpdateProfileCopyIsDeletedAtTheNextCommit() throws {
        let fixture = try makeLifecycleFixture(name: "u5-aside-commit")
        let lifecycle = try activateFixture(fixture)
        _ = try lifecycle.backupProfile()
        try Data("migrated".utf8).write(to: fixture.profile.appendingPathComponent("Default/Web Data"), options: .atomic)
        _ = try lifecycle.rollback()
        let asides = { ((try? FileManager.default.contentsOfDirectory(atPath: fixture.root.path)) ?? []).filter { $0.hasPrefix("Arc profile from failed update ") } }
        requireEqual(asides().count, 1)

        try restoreGenerationTwoArtifacts(fixture)
        let next = try activateFixture(fixture)
        let backup = try next.backupProfile()
        requireEqual(backup.result, "created")
        let commit = try next.commit()
        requireEqual(commit.result, "committed")
        requireEqual(asides().count, 0)
        try requireFileString(fixture.profile.appendingPathComponent("Default/Web Data"), "web-data-v1")
    }

    @Test
    func cleanupRemovesFailedUpdateProfileCopiesOlderThanTheirNameDate() throws {
        let fixture = try makeLifecycleFixture(name: "u5-aside-cleanup")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let old = fixture.root.appendingPathComponent("Arc profile from failed update 2020-01-01-000000", isDirectory: true)
        let recent = fixture.root.appendingPathComponent("Arc profile from failed update \(formatter.string(from: Date()))", isDirectory: true)
        let unrelated = fixture.root.appendingPathComponent("Arc profile from failed update notes", isDirectory: true)
        for directory in [old, recent, unrelated] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: directory.appendingPathComponent("Preferences"))
        }
        _ = try fixture.lifecycle().cleanup()
        requireTrue(!FileManager.default.fileExists(atPath: old.path))
        requireTrue(FileManager.default.fileExists(atPath: recent.path))
        requireTrue(FileManager.default.fileExists(atPath: unrelated.path))
        requireTrue(FileManager.default.fileExists(atPath: fixture.profile.appendingPathComponent("Default/Web Data").path))
    }

    @Test
    func rollbackRestoresAfterAnUnlistedProfileDatabaseChanged() throws {
        let fixture = try makeLifecycleFixture(name: "u5-rollback-unlisted-db")
        let defaultProfile = fixture.profile.appendingPathComponent("User Data/Default", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultProfile.appendingPathComponent("Network", isDirectory: true), withIntermediateDirectories: true)
        let accountData = defaultProfile.appendingPathComponent("Account Web Data")
        let trustTokens = defaultProfile.appendingPathComponent("Network/Trust Tokens")
        try Data("account-v1".utf8).write(to: accountData)
        try Data("tokens-v1".utf8).write(to: trustTokens)
        let lifecycle = try activateFixture(fixture)
        _ = try lifecycle.backupProfile()

        let handle = try FileHandle(forWritingTo: accountData)
        try handle.write(contentsOf: Data("account-v2-longer".utf8))
        try handle.close()
        let output = try lifecycle.rollback()
        requireEqual(output.result, "rolled_back")
        try requireFileString(accountData, "account-v1")
        try requireFileString(trustTokens, "tokens-v1")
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
        try requireActive(fixture.layout, "Generations/2")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .rollingBack)

        let output = try fixture.lifecycle().rollback()
        requireEqual(output.result, "rolled_back")
        try requireFileString(fixture.profile.appendingPathComponent("Default/Web Data"), "web-data-v1")
        try requireActive(fixture.layout, "Generations/1")
    }


    @Test
    func interruptedRestoreSetsAsideAProfileThatReappeared() throws {
        let fixture = try makeLifecycleFixture(name: "u5-restore-reappeared")
        let crashing = try activateFixture(fixture)
        _ = try crashing.backupProfile()
        try Data("migrated".utf8).write(to: fixture.profile.appendingPathComponent("Default/Web Data"), options: .atomic)
        crashing.crashFaultPoint = .afterProfileMovedAside
        requireThrows(try crashing.rollback())
        try FileManager.default.createDirectory(at: fixture.profile, withIntermediateDirectories: true)
        try Data("fresh".utf8).write(to: fixture.profile.appendingPathComponent("Local State"))

        let output = try fixture.lifecycle().rollback()
        requireEqual(output.result, "rolled_back")
        try requireFileString(fixture.profile.appendingPathComponent("Default/Web Data"), "web-data-v1")
        let asides = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).filter { $0.hasPrefix("Arc profile from failed update ") }
        requireEqual(asides.count, 2)
    }

    @Test
    func failedProfileRestoreKeepsTheNewerEngineActive() throws {
        let fixture = try makeLifecycleFixture(name: "u5-restore-fails")
        let lifecycle = try activateFixture(fixture)
        _ = try lifecycle.backupProfile()
        let webData = fixture.profile.appendingPathComponent("Default/Web Data")
        try Data("migrated".utf8).write(to: webData, options: .atomic)
        chmod(fixture.root.path, 0o555)
        defer { chmod(fixture.root.path, 0o755) }

        requireThrows(try lifecycle.rollback())
        try requireActive(fixture.layout, "Generations/2")
        try requireFileString(webData, "migrated")
        let failedState = try StateStore.loadState(layout: fixture.layout)
        requireEqual(failedState.phase, .rollingBack)

        chmod(fixture.root.path, 0o755)
        let output = try fixture.lifecycle().rollback()
        requireEqual(output.result, "rolled_back")
        try requireActive(fixture.layout, "Generations/1")
        try requireFileString(webData, "web-data-v1")
    }

    @Test
    func crashAfterBackupCopyIsCleanedUpAndRetried() throws {
        let fixture = try makeLifecycleFixture(name: "u5-crash-backup-copy")
        let crashing = try activateFixture(fixture)
        crashing.crashFaultPoint = .afterBackupCopy
        requireThrows(try crashing.backupProfile())
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.backupRoot.path)
        requireTrue(!names.contains { $0.hasPrefix("Arc profile backup ") })
        let output = try fixture.lifecycle().backupProfile()
        requireEqual(output.result, "created")
        let backupPath = try XCTUnwrapWithIssue(output.backupPath)
        requireTrue(FileManager.default.fileExists(atPath: backupPath))
    }

    @Test
    func crashBeforeCommitStateCanBeRetriedWithoutADanglingBackup() throws {
        let fixture = try makeLifecycleFixture(name: "u5-crash-commit")
        let crashing = try activateFixture(fixture)
        let backup = try crashing.backupProfile()
        let backupPath = try XCTUnwrapWithIssue(backup.backupPath)
        crashing.crashFaultPoint = .beforeCommitState
        requireThrows(try crashing.commit())
        var state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireTrue(state.activation?.commitStartedAt != nil)
        requireTrue(!FileManager.default.fileExists(atPath: backupPath))
        let supervised = try fixture.lifecycle(processExists: { _ in false }).supervise(pid: 321)
        requireEqual(supervised.result, "commit_in_progress")
        try requireActive(fixture.layout, "Generations/2")
        let output = try fixture.lifecycle().commit()
        requireEqual(output.result, "committed")
        state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .idle)
    }

    @Test
    func crashesAroundRollbackRenameAreRecovered() throws {
        for point in [FaultPoint.beforeRollbackRename, .afterRollbackRename] {
            let fixture = try makeLifecycleFixture(name: "u5-crash-rollback-\(point.rawValue)")
            let crashing = try activateFixture(fixture)
            crashing.crashFaultPoint = point
            requireThrows(try crashing.rollback())
            var state = try StateStore.loadState(layout: fixture.layout)
            requireEqual(state.phase, .rollingBack)
            let expectedDuringCrash = point == .beforeRollbackRename ? "Generations/2" : "Generations/1"
            try requireActive(fixture.layout, expectedDuringCrash)
            let output = try fixture.lifecycle().rollback()
            requireEqual(output.result, "rolled_back")
            try requireActive(fixture.layout, "Generations/1")
            state = try StateStore.loadState(layout: fixture.layout)
            requireEqual(state.phase, .idle)
        }
    }

    @Test
    func leftoverProcessMatchingExcludesTheCallerChain() {
        let needles = ["/Applications/Arc.app/Contents/"]
        requireTrue(!UpdateLifecycle.leftoverProcessLineMatches("  123 /Applications/Arc.app/Contents/MacOS/Arc", needles: needles, excludedPIDs: [123]))
        requireTrue(UpdateLifecycle.leftoverProcessLineMatches("  124 /Applications/Arc.app/Contents/Frameworks/helper", needles: needles, excludedPIDs: [123]))
    }

    @Test
    func missingRelaunchGraceOutlastsASlowLaunch() {
        requireTrue(LifecycleOptions().relaunchAppearanceTimeout >= 10)
    }

    @Test
    func superviseRetriesFailedRelaunchAndClearsTheDeathWhenAllFail() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-relaunch-fails")
        _ = try activateFixture(fixture)
        let log = fixture.root.appendingPathComponent("update.log")
        var opens = 0
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            logger: UpdateLogger(file: log),
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            pollInterval: 0.01,
            openArc: {
                opens += 1
                throw POSIXError(.ECONNABORTED)
            },
            processExists: { _ in false },
            findArcProcess: { _ in nil },
            relaunchAppearanceTimeout: 0.02,
            relaunchRetryDelays: [0.01, 0.02],
            relaunchRetryTimeout: 0.5
        ))
        let output = try lifecycle.supervise(pid: 123)
        requireEqual(output.result, "relaunch_failed")
        requireTrue(opens >= 3)
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.activation?.launchCrashes, 0)
        try requireActive(fixture.layout, "Generations/2")
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        requireTrue(text.contains("probation_relaunch_attempt"))
        requireTrue(text.contains("outcome=failed"))
        requireTrue(text.contains("probation_relaunch_failed"))
        requireTrue(!text.contains("rollback_started"))
    }

    @Test
    func superviseRelaunchRetryCanSucceed() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-relaunch-retry")
        _ = try activateFixture(fixture)
        var opens = 0
        let output = try fixture.lifecycle(openArc: {
            opens += 1
            if opens == 1 { throw POSIXError(.ECONNABORTED) }
        }, processExists: { pid in
            if pid == 124 {
                try? UserStateStore.update(at: fixture.userStateFile) { $0.cleanExit = true }
            }
            return false
        }, findArcProcess: { _ in opens >= 2 ? 124 : nil }).supervise(pid: 123)
        requireEqual(output.result, "clean_exit")
        requireEqual(opens, 2)
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.activation?.launchCrashes, 0)
    }

    @Test
    func superviseRollsBackALaunchThatCrashesLateAfterAnEarlierDeath() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-late-crash-loop")
        _ = try activateFixture(fixture)
        var state = try StateStore.loadState(layout: fixture.layout)
        state.activation?.launchCrashes = 1
        try StateStore.saveState(state, layout: fixture.layout)
        let started = Date()
        let output = try fixture.lifecycle(openArc: {}, processExists: { _ in
            Date().timeIntervalSince(started) < 0.3
        }).supervise(pid: 123)
        requireEqual(output.result, "rolled_back")
        requireEqual(output.reason, "two_launches_died")
        try requireActive(fixture.layout, "Generations/1")
    }

    @Test
    func superviseDoesNotLaunchASecondArcWhenOpenFailsButArcStarted() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-open-error-arc-running")
        _ = try activateFixture(fixture)
        var opens = 0
        let output = try fixture.lifecycle(openArc: {
            opens += 1
            throw POSIXError(.ECONNABORTED)
        }, processExists: { pid in
            if pid == 124 {
                try? UserStateStore.update(at: fixture.userStateFile) { $0.cleanExit = true }
            }
            return false
        }, findArcProcess: { _ in opens >= 1 ? 124 : nil }).supervise(pid: 123)
        requireEqual(output.result, "clean_exit")
        requireEqual(opens, 1)
    }

    @Test
    func superviseNoticesASupervisedProcessThatBecameAZombie() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-zombie")
        _ = try activateFixture(fixture)
        var child = pid_t()
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        requireEqual(posix_spawn(&child, "/usr/bin/true", nil, nil, &argv, environ), 0)
        free(argv[0])
        defer { waitpid(child, nil, 0) }
        usleep(300_000)
        requireEqual(kill(child, 0), 0)
        let output = try fixture.lifecycle(openArc: {}).supervise(pid: child)
        requireEqual(output.result, "rolled_back")
    }

    @Test
    func rollbackAfterTwoDeathsRetriesTheReopen() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-rollback-reopen-retry")
        _ = try activateFixture(fixture)
        var state = try StateStore.loadState(layout: fixture.layout)
        state.activation?.launchCrashes = 1
        try StateStore.saveState(state, layout: fixture.layout)
        var opens = 0
        let output = try fixture.lifecycle(openArc: {
            opens += 1
            if opens == 1 { throw POSIXError(.ECONNABORTED) }
        }, processExists: { _ in false }).supervise(pid: 123)
        requireEqual(output.result, "rolled_back")
        requireEqual(opens, 2)
        try requireActive(fixture.layout, "Generations/1")
    }

    @Test
    func superviseFallsBackToPosixSpawnWhenOpenFails() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-posix-fallback")
        _ = try activateFixture(fixture)
        let app = try linkedApplicationsDirectory(root: fixture.root).appendingPathComponent("Fake Arc.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Arc")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        let fakeOpen = fixture.root.appendingPathComponent("fake-open")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: fakeOpen)
        chmod(fakeOpen.path, 0o755)
        let log = fixture.root.appendingPathComponent("update.log")
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            logger: UpdateLogger(file: log),
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            arcApplication: app,
            openExecutable: fakeOpen,
            pollInterval: 0.01,
            processExists: { pid in
                if pid != 123 {
                    try? UserStateStore.update(at: fixture.userStateFile) { $0.cleanExit = true }
                }
                return false
            },
            relaunchAppearanceTimeout: 0.8,
            relaunchRetryDelays: [0.01],
            relaunchRetryTimeout: 0.5
        ))
        let output = try lifecycle.supervise(pid: 123)
        requireEqual(output.result, "clean_exit")
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        requireTrue(text.contains("method=posix_spawn"))
        requireTrue(text.contains("outcome=found"))
    }

    @Test
    func superviseSeesARelaunchThatDiesBeforeOpenReturns() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-open-race")
        _ = try activateFixture(fixture)
        let app = try linkedApplicationsDirectory(root: fixture.root).appendingPathComponent("Fake Arc.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Arc")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        var launched: [Process] = []
        let log = fixture.root.appendingPathComponent("update.log")
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            logger: UpdateLogger(file: log),
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            arcApplication: app,
            pollInterval: 0.25,
            openArc: {
                guard launched.isEmpty else { return }
                let process = Process()
                process.executableURL = executable
                process.arguments = ["0.15"]
                try process.run()
                launched.append(process)
                usleep(600_000)
            },
            relaunchAppearanceTimeout: 60
        ))
        let started = Date()
        let output = try lifecycle.supervise(pid: finished.processIdentifier)
        requireEqual(output.result, "rolled_back")
        requireTrue(Date().timeIntervalSince(started) < 20)
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        requireTrue(text.contains("attempt=2"))
        requireTrue(!text.contains("probation_relaunch_not_seen"))
    }

    @Test
    func superviseFollowsTheRelaunchedArcAndRollsBackOnItsDeath() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise")
        _ = try activateFixture(fixture)
        var opens = 0
        let lifecycle = fixture.lifecycle(openArc: { opens += 1 }, processExists: { _ in false }, findArcProcess: { excluded in
            opens == 1 && excluded != 124 ? 124 : nil
        })
        let output = try lifecycle.supervise(pid: 123)
        requireEqual(output.result, "rolled_back")
        requireEqual(opens, 2)
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .idle)
        try requireActive(fixture.layout, "Generations/1")
    }

    @Test
    func superviseRollsBackWhenARelaunchDiesBeforeTheNextPoll() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-scan")
        _ = try activateFixture(fixture)
        let app = try linkedApplicationsDirectory(root: fixture.root).appendingPathComponent("Fake Arc.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Arc")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        var launched: [Process] = []
        defer {
            for process in launched where process.isRunning { process.terminate() }
        }
        let log = fixture.root.appendingPathComponent("update.log")
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            logger: UpdateLogger(file: log),
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            arcApplication: app,
            pollInterval: 0.02,
            openArc: {
                guard launched.isEmpty else { return }
                let process = Process()
                process.executableURL = executable
                process.arguments = ["0.4"]
                try process.run()
                launched.append(process)
            },
            relaunchAppearanceTimeout: 3
        ))
        let output = try lifecycle.supervise(pid: finished.processIdentifier)
        requireEqual(output.result, "rolled_back")
        requireEqual(launched.count, 1)
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        requireTrue(text.contains("attempt=2"))
        requireTrue(!text.contains("probation_relaunch_not_seen"))
    }

    @Test
    func superviseRollsBackWhenTheRelaunchedArcNeverAppears() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-unseen")
        _ = try activateFixture(fixture)
        var opens = 0
        let output = try fixture.lifecycle(openArc: { opens += 1 }, processExists: { _ in false }).supervise(pid: 123)
        requireEqual(output.result, "rolled_back")
        requireEqual(opens, 2)
        try requireActive(fixture.layout, "Generations/1")
        let layout = fixture.layout
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 1001).path))
        requireTrue(!FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: 14).path))
        requireTrue(FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 1000).path))
        requireTrue(FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: 13).path))
    }

    @Test
    func superviseHandsOffWhenAnUnidentifiedArcHoldsTheRunLock() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-handoff")
        _ = try activateFixture(fixture)
        let holder = try holdSharedRunLock(fixture)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }
        var opens = 0
        let output = try fixture.lifecycle(openArc: { opens += 1 }, processExists: { _ in false }).supervise(pid: 123)
        requireEqual(output.result, "handed_off")
        requireEqual(opens, 1)
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.activation?.launchCrashes, 1)
    }

    @Test
    func superviseMovesToASurvivingSecondInstanceWithoutCountingACrash() throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-survivor")
        _ = try activateFixture(fixture)
        var survivorAlive = true
        let output = try fixture.lifecycle(processExists: { pid in
            if pid == 200 {
                survivorAlive = false
                try? UserStateStore.update(at: fixture.userStateFile) { $0.cleanExit = true }
                return false
            }
            return false
        }, findArcProcess: { excluded in survivorAlive && excluded != 200 ? 200 : nil }).supervise(pid: 123)
        requireEqual(output.result, "clean_exit")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.activation?.launchCrashes, 0)
    }

    @Test
    func superviseTreatsCleanExitAsContinuingProbation() throws {
        let fixture = try makeLifecycleFixture(name: "u5-clean-exit")
        _ = try activateFixture(fixture)
        let output = try fixture.lifecycle(processExists: { _ in
            try? UserStateStore.update(at: fixture.userStateFile) { $0.cleanExit = true }
            return false
        }).supervise(pid: 123)
        requireEqual(output.result, "clean_exit")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireEqual(state.activation?.launchCrashes, 0)
        let cleanExitState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(cleanExitState.cleanExit, false)
    }

    @Test
    func superviseIgnoresACleanExitMarkerLeftByAnEarlierSession() throws {
        let fixture = try makeLifecycleFixture(name: "u5-stale-clean-exit")
        _ = try activateFixture(fixture)
        var userState = UserState()
        userState.cleanExit = true
        try UserStateStore.save(userState, to: fixture.userStateFile)
        let holder = try holdSharedRunLock(fixture)
        defer {
            if holder.isRunning { holder.terminate() }
            holder.waitUntilExit()
        }
        let output = try fixture.lifecycle(openArc: {}, processExists: { _ in false }).supervise(pid: 123)
        requireEqual(output.result, "handed_off")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.activation?.launchCrashes, 1)
    }

    @Test
    func secondSupervisorForTheSamePidDoesNotRun() async throws {
        let fixture = try makeLifecycleFixture(name: "u5-supervise-single")
        _ = try activateFixture(fixture)
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            var alive: Bool { lock.lock(); defer { lock.unlock() }; return value }
            func stop() { lock.lock(); value = false; lock.unlock() }
        }
        let flag = Flag()
        let first = fixture.lifecycle(processExists: { _ in
            if !flag.alive { try? UserStateStore.update(at: fixture.userStateFile) { $0.cleanExit = true } }
            return flag.alive
        })
        async let running = Task { try first.supervise(pid: 321) }.value
        try await Task.sleep(nanoseconds: 100_000_000)
        let second = try fixture.lifecycle(processExists: { _ in false }).supervise(pid: 321)
        requireEqual(second.result, "already_supervised")
        flag.stop()
        let firstOutput = try await running
        requireEqual(firstOutput.result, "clean_exit")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.activation?.launchCrashes, 0)
    }

    @Test
    func checkDuringProbationIsBusyAndDoesNotEraseLifecycleState() async throws {
        let fixture = try makeLifecycleFixture(name: "u5-check-probation")
        _ = try activateFixture(fixture)
        let coordinator = UpdateCoordinator(storeRoot: fixture.store, options: UpdaterOptions(manifestURLs: ["http://127.0.0.1:1/unused.json"]))
        let outcome = try await coordinator.check(manual: true)
        requireEqual(outcome.result, "busy")
        requireEqual(outcome.state, "probation")
        let state = try StateStore.loadState(layout: fixture.layout)
        requireEqual(state.phase, .probation)
        requireTrue(state.activation != nil)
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
    func cleanupKeepsContentOfAnInterruptedStagingTransaction() throws {
        let fixture = try makeLifecycleFixture(name: "u5-cleanup-transaction")
        let layout = fixture.layout
        let engine = layout.engineDirectory(serial: 1002)
        let runtime = layout.runtimeDirectory(serial: 15)
        try FileManager.default.createDirectory(at: engine.appendingPathComponent("ArcCore.framework"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        var state = UpdateState()
        state.phase = .verifying
        state.transaction = UpdateTransaction(
            id: "txn",
            releaseID: "next",
            manifestSerial: 9,
            targetEngineSerial: 1002,
            targetRuntimeSerial: 15,
            generation: 3,
            manifestEnvelopeFile: layout.stagingDirectory.appendingPathComponent("txn/manifest.json").path,
            assets: [],
            createdAt: Date(),
            updatedAt: Date()
        )
        try StateStore.saveState(state, layout: layout)
        let output = try fixture.lifecycle().cleanup()
        requireEqual(output.result, "cleaned")
        requireTrue(FileManager.default.fileExists(atPath: engine.path))
        requireTrue(FileManager.default.fileExists(atPath: runtime.path))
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
    func cliActivationWaitsForFakeArcRunLock() throws {
        let fixture = try makeLifecycleFixture(name: "u5-cli-runlock")
        try stageGenerationTwo(fixture: fixture)
        let ready = fixture.root.appendingPathComponent("fake-arc-ready")
        let script = "import fcntl,time,sys; f=open(sys.argv[1],'a'); fcntl.flock(f,fcntl.LOCK_SH); open(sys.argv[2],'w').write('ready'); time.sleep(30)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script, fixture.layout.runLockFile.path, ready.path]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline {
            usleep(20_000)
        }
        requireTrue(FileManager.default.fileExists(atPath: ready.path))

        let helper = testUpdaterExecutable().path
        let locked = try runProcess(helper, [
            "activate", "--store", fixture.store.path,
            "--profile", fixture.profile.path,
            "--user-state", fixture.userStateFile.path,
            "--backup-root", fixture.backupRoot.path,
            "--arc-app", fixture.root.appendingPathComponent("Test Applications/Arc.app", isDirectory: true).path,
            "--log-file", fixture.root.appendingPathComponent("update.log").path
        ])
        requireEqual(locked.status, 0)
        let lockedOutput = try decodeLifecycleOutput(locked.stdout)
        requireEqual(lockedOutput.result, "deferred")

        process.terminate()
        process.waitUntilExit()
        let activated = try runProcess(helper, [
            "activate", "--store", fixture.store.path,
            "--profile", fixture.profile.path,
            "--user-state", fixture.userStateFile.path,
            "--backup-root", fixture.backupRoot.path,
            "--arc-app", fixture.root.appendingPathComponent("Test Applications/Arc.app", isDirectory: true).path,
            "--log-file", fixture.root.appendingPathComponent("update.log").path
        ])
        requireEqual(activated.status, 0)
        let output = try decodeLifecycleOutput(activated.stdout)
        requireEqual(output.result, "activated")
        try requireActive(fixture.layout, "Generations/2")
    }

    @Test
    func cliRelaunchWaitsForFakeArcPidAndUsesFakeOpen() async throws {
        let fixture = try makeLifecycleFixture(name: "u5-cli-relaunch")
        let marker = fixture.root.appendingPathComponent("opened")
        let fakeOpen = fixture.root.appendingPathComponent("fake-open")
        let openScript = """
        #!/bin/sh
        printf '%s\\n' "$1" >> "\(marker.path)"
        """
        try Data(openScript.utf8).write(to: fakeOpen)
        chmod(fakeOpen.path, 0o755)
        let fakeArcApp = fixture.root.appendingPathComponent("Fake Arc.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeArcApp, withIntermediateDirectories: true)
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
            sleeper.waitUntilExit()
        }
        let helper = testUpdaterExecutable().path
        async let result = Task {
            try runProcess(helper, [
                "relaunch", "--wait-pid", String(sleeper.processIdentifier),
                "--store", fixture.store.path,
                "--profile", fixture.profile.path,
                "--user-state", fixture.userStateFile.path,
                "--backup-root", fixture.backupRoot.path,
                "--log-file", fixture.root.appendingPathComponent("update.log").path,
                "--arc-app", fakeArcApp.path,
                "--test-open-executable", fakeOpen.path
            ], environment: [
                "ARC_ALIVE_UPDATE_TEST_RELAUNCH_TIMEOUT": "3",
                "ARC_ALIVE_UPDATE_TEST_POLL_INTERVAL": "0.02"
            ])
        }.value
        try await Task.sleep(nanoseconds: 100_000_000)
        sleeper.terminate()
        sleeper.waitUntilExit()
        let completed = try await result
        requireEqual(completed.status, 0)
        let output = try decodeLifecycleOutput(completed.stdout)
        requireEqual(output.result, "relaunched")
        let opened = String(decoding: try Data(contentsOf: marker), as: UTF8.self)
        requireTrue(opened.contains(fakeArcApp.path))
        let userState = try UserStateStore.load(from: fixture.userStateFile)
        requireTrue(userState.relaunchRequestedAt != nil)
    }

    @Test
    func userStateUpdatesWaitForTheUserStateLock() async throws {
        let fixture = try makeLifecycleFixture(name: "u5-user-state-lock")
        var held: BlockingFileLock? = try BlockingFileLock(url: UserStateStore.lockFile(for: fixture.userStateFile))
        let url = fixture.userStateFile
        let writer = Task.detached {
            try UserStateStore.update(at: url) { $0.cleanExit = true }
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        let before = try UserStateStore.load(from: url)
        requireEqual(before.cleanExit, false)
        held = nil
        _ = held
        try await writer.value
        let after = try UserStateStore.load(from: url)
        requireEqual(after.cleanExit, true)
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
            private let lock = NSLock()
            private var aliveStorage = true
            private var openStorage = 0

            var alive: Bool {
                lock.lock()
                defer { lock.unlock() }
                return aliveStorage
            }

            var opens: Int {
                lock.lock()
                defer { lock.unlock() }
                return openStorage
            }

            func stop() {
                lock.lock()
                aliveStorage = false
                lock.unlock()
            }

            func opened() {
                lock.lock()
                openStorage += 1
                lock.unlock()
            }
        }
        let shared = State()
        let lifecycle1 = fixture.lifecycle(openArc: {
            shared.opened()
        }, processExists: { _ in
            shared.alive
        })
        let lifecycle2 = fixture.lifecycle(openArc: {
            shared.opened()
        }, processExists: { _ in
            shared.alive
        })
        async let first = Task { try lifecycle1.relaunch(waitPID: 321) }.value
        try await Task.sleep(nanoseconds: 30_000_000)
        async let second = Task { try lifecycle2.relaunch(waitPID: 321) }.value
        try await Task.sleep(nanoseconds: 30_000_000)
        shared.stop()
        let firstOutput = try await first
        let secondOutput = try await second
        let results = [firstOutput.result, secondOutput.result].sorted()
        requireEqual(results, ["relaunched", "superseded"])
        requireEqual(shared.opens, 1)
        let finalUserState = try UserStateStore.load(from: fixture.userStateFile)
        requireTrue(finalUserState.relaunchRequestedAt != nil)
    }
}


func holdSharedRunLock(_ fixture: LifecycleFixture) throws -> Process {
    let ready = fixture.root.appendingPathComponent("run-lock-holder-ready")
    let script = "import fcntl,time,sys; f=open(sys.argv[1],'a'); fcntl.flock(f,fcntl.LOCK_SH); open(sys.argv[2],'w').write('ready'); time.sleep(30)"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-c", script, fixture.layout.runLockFile.path, ready.path]
    try process.run()
    let deadline = Date().addingTimeInterval(5)
    while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline {
        usleep(20_000)
    }
    requireTrue(FileManager.default.fileExists(atPath: ready.path))
    return process
}

func requireActive(_ layout: StoreLayout, _ expected: String) throws {
    let actual = try FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
    requireEqual(actual, expected)
}

func requireFileString(_ url: URL, _ expected: String) throws {
    let data = try Data(contentsOf: url)
    requireEqual(String(decoding: data, as: UTF8.self), expected)
}


func decodeLifecycleOutput(_ stdout: String) throws -> LifecycleOutput {
    let line = stdout.split(separator: "\n").last.map(String.init) ?? stdout
    return try JSONDecoder().decode(LifecycleOutput.self, from: Data(line.utf8))
}

func XCTUnwrapWithIssue<T>(_ value: T?) throws -> T {
    guard let value else {
        Issue.record("expected a value")
        throw TestFailure(description: "expected a value")
    }
    return value
}
