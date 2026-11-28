import Darwin
import Foundation
import ArcAliveUpdateCore

public struct LifecycleOptions {
    public var logger: UpdateLogger?
    public var now: () -> Date
    public var profileDirectory: URL
    public var userStateFile: URL
    public var backupRoot: URL
    public var engineCacheDirectory: URL?
    public var arcApplication: URL
    public var openExecutable: URL
    public var relaunchTimeout: TimeInterval
    public var pollInterval: TimeInterval
    public var openArc: (() throws -> Void)?
    public var processExists: ((Int32) -> Bool)?
    public var cloneSupported: ((URL) -> Bool)?
    public var availableCapacity: ((URL) -> UInt64)?
    public var findArcProcess: ((Int32) -> Int32?)?
    public var relaunchAppearanceTimeout: TimeInterval
    public var supervisorHandoffTimeout: TimeInterval
    public var relaunchRetryDelays: [TimeInterval]
    public var relaunchRetryTimeout: TimeInterval
    public var channel: String
    public var manifestURLs: [String]?
    public var rootKeys: [Ed25519PublicKey]
    public var http: HTTPClientOptions
    public var stagedManifestRefreshAge: TimeInterval
    public var automaticMinimumInterval: TimeInterval
    public var activationRefreshBudget: TimeInterval
    public var allowsActivationManifestRefresh: Bool

    public init(
        logger: UpdateLogger? = nil,
        now: @escaping () -> Date = Date.init,
        profileDirectory: URL = UserStateStore.defaultProfileDirectory(),
        userStateFile: URL = UserStateStore.defaultUserStateFile(),
        backupRoot: URL = UserStateStore.defaultBackupRoot(),
        engineCacheDirectory: URL? = nil,
        arcApplication: URL = URL(fileURLWithPath: "/Applications/Arc.app"),
        openExecutable: URL = URL(fileURLWithPath: "/usr/bin/open"),
        relaunchTimeout: TimeInterval = 600,
        pollInterval: TimeInterval = 0.25,
        openArc: (() throws -> Void)? = nil,
        processExists: ((Int32) -> Bool)? = nil,
        cloneSupported: ((URL) -> Bool)? = nil,
        availableCapacity: ((URL) -> UInt64)? = nil,
        findArcProcess: ((Int32) -> Int32?)? = nil,
        relaunchAppearanceTimeout: TimeInterval = 15,
        supervisorHandoffTimeout: TimeInterval = 60,
        relaunchRetryDelays: [TimeInterval] = [0.5, 1, 2, 4, 4, 4, 4, 4, 4],
        relaunchRetryTimeout: TimeInterval = 30,
        channel: String = "stable",
        manifestURLs: [String]? = nil,
        rootKeys: [Ed25519PublicKey] = TrustAnchors.production,
        http: HTTPClientOptions = HTTPClientOptions(),
        stagedManifestRefreshAge: TimeInterval = 4 * 3_600,
        automaticMinimumInterval: TimeInterval = 3_600,
        activationRefreshBudget: TimeInterval = 3,
        allowsActivationManifestRefresh: Bool = true
    ) {
        self.logger = logger
        self.now = now
        self.profileDirectory = profileDirectory
        self.userStateFile = userStateFile
        self.backupRoot = backupRoot
        self.engineCacheDirectory = engineCacheDirectory ?? UserStateStore.engineCacheDirectory(forProfile: profileDirectory)
        self.arcApplication = arcApplication
        self.openExecutable = openExecutable
        self.relaunchTimeout = relaunchTimeout
        self.pollInterval = pollInterval
        self.openArc = openArc
        self.processExists = processExists
        self.cloneSupported = cloneSupported
        self.availableCapacity = availableCapacity
        self.findArcProcess = findArcProcess
        self.relaunchAppearanceTimeout = relaunchAppearanceTimeout
        self.supervisorHandoffTimeout = supervisorHandoffTimeout
        self.relaunchRetryDelays = relaunchRetryDelays
        self.relaunchRetryTimeout = relaunchRetryTimeout
        self.channel = channel
        self.manifestURLs = manifestURLs
        self.rootKeys = rootKeys
        self.http = http
        self.stagedManifestRefreshAge = stagedManifestRefreshAge
        self.automaticMinimumInterval = automaticMinimumInterval
        self.activationRefreshBudget = activationRefreshBudget
        self.allowsActivationManifestRefresh = allowsActivationManifestRefresh
    }
}

public struct LifecycleOutput: Codable, Equatable, Sendable {
    public var schema: Int
    public var command: String
    public var ok: Bool
    public var result: String
    public var state: String?
    public var generation: Int?
    public var fromGeneration: Int?
    public var toGeneration: Int?
    public var releaseID: String?
    public var reason: String?
    public var backupPath: String?
    public var removedGenerations: Int?
    public var removedEngines: Int?
    public var removedRuntimes: Int?

    public init(command: String, result: String, state: HelperPhase? = nil, generation: Int? = nil, fromGeneration: Int? = nil, toGeneration: Int? = nil, releaseID: String? = nil, reason: String? = nil, backupPath: String? = nil, removedGenerations: Int? = nil, removedEngines: Int? = nil, removedRuntimes: Int? = nil, ok: Bool = true) {
        schema = 1
        self.command = command
        self.ok = ok
        self.result = result
        self.state = state?.rawValue
        self.generation = generation
        self.fromGeneration = fromGeneration
        self.toGeneration = toGeneration
        self.releaseID = releaseID
        self.reason = reason
        self.backupPath = backupPath
        self.removedGenerations = removedGenerations
        self.removedEngines = removedEngines
        self.removedRuntimes = removedRuntimes
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case command
        case ok
        case result
        case state
        case generation
        case fromGeneration = "from_generation"
        case toGeneration = "to_generation"
        case releaseID = "release_id"
        case reason
        case backupPath = "backup_path"
        case removedGenerations = "removed_generations"
        case removedEngines = "removed_engines"
        case removedRuntimes = "removed_runtimes"
    }
}

public enum RunLockMode {
    case shared
    case exclusive
}

public final class RunLock {
    private let descriptor: Int32

    public init(layout: StoreLayout, mode: RunLockMode, blocking: Bool = false) throws {
        let path = layout.runLockFile.path
        descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let number = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: number) ?? .EIO)
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw UpdaterError.invalidStore("run.lock is not a regular file")
        }
        guard status.st_uid == getuid() else {
            close(descriptor)
            throw UpdaterError.notOwner("run.lock is owned by uid \(status.st_uid)")
        }
        guard status.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            close(descriptor)
            throw UpdaterError.invalidStore("run.lock is writable by other users")
        }
        var operation = mode == .shared ? LOCK_SH : LOCK_EX
        if !blocking { operation |= LOCK_NB }
        if flock(descriptor, operation) != 0 {
            let number = errno
            close(descriptor)
            if number == EWOULDBLOCK || number == EAGAIN {
                throw UpdaterError.lockBusy
            }
            throw POSIXError(POSIXErrorCode(rawValue: number) ?? .EIO)
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

final class BlockingFileLock {
    private let descriptor: Int32

    init(url: URL, blocking: Bool = true) throws {
        descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if flock(descriptor, blocking ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let number = errno
            close(descriptor)
            if number == EWOULDBLOCK || number == EAGAIN {
                throw UpdaterError.lockBusy
            }
            throw POSIXError(POSIXErrorCode(rawValue: number) ?? .EIO)
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

private struct RelaunchRequest: Codable {
    var id: String
    var waitPID: Int32
    var startedAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case waitPID = "wait_pid"
        case startedAt = "started_at"
    }
}

public final class UpdateLifecycle {
    static let failedProfileRetention: TimeInterval = 14 * 86_400

    public let layout: StoreLayout
    public var options: LifecycleOptions
    public var crashFaultPoint: FaultPoint?

    public init(storeRoot: URL, options: LifecycleOptions = LifecycleOptions()) {
        layout = StoreLayout(root: storeRoot)
        self.options = options
    }

    public func activate(callerPID: Int32? = nil) throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        var state = try StateStore.loadState(layout: layout)
        try recoverActivating(state: &state)
        if state.phase == .probation, let activation = state.activation {
            return LifecycleOutput(command: "activate", result: "activated", state: state.phase, generation: activation.toGeneration, fromGeneration: activation.fromGeneration, toGeneration: activation.toGeneration, releaseID: activation.releaseID, reason: "recovered")
        }
        if state.phase == .rollingBack, let rollback = state.rollback {
            try performRollbackLocked(state: &state, rollback: rollback)
            return LifecycleOutput(command: "activate", result: "rolled_back", state: .idle, generation: rollback.toGeneration, fromGeneration: rollback.fromGeneration, toGeneration: rollback.toGeneration, releaseID: rollback.releaseID)
        }
        guard state.phase == .staged, let stagedGeneration = state.stagedGeneration else {
            return LifecycleOutput(command: "activate", result: "no_staged_update", state: state.phase)
        }
        let activeGeneration = try requiredActiveGenerationNumber()
        guard activeGeneration != stagedGeneration else {
            throw UpdaterError.invalidStore("staged generation \(stagedGeneration) is already active")
        }
        var target = try validateGeneration(stagedGeneration, requireExternalCapability: true)
        if options.now().timeIntervalSince(target.createdAt) >= options.stagedManifestRefreshAge {
            try refreshManifestBeforeActivation(state: &state, generation: stagedGeneration)
            state = try StateStore.loadState(layout: layout)
            guard state.phase == .staged, state.stagedGeneration == stagedGeneration else {
                return LifecycleOutput(command: "activate", result: "no_staged_update", state: state.phase, generation: stagedGeneration, reason: "staged_generation_changed")
            }
            target = try validateGeneration(stagedGeneration, requireExternalCapability: true)
        }
        let current = try validateGeneration(activeGeneration, requireExternalCapability: false)
        if let refusal = activationRefusal(state: state, target: target, current: current) {
            let releaseID = state.stagedReleaseID ?? target.releaseID
            try discardRefusedGenerationForActivation(stagedGeneration, refusal: refusal, metadata: target, state: &state)
            return LifecycleOutput(command: "activate", result: "discarded", state: .idle, generation: stagedGeneration, releaseID: releaseID, reason: "held")
        }
        if target.engineSerial != current.engineSerial {
            do {
                try preflightProfileBackup()
            } catch UpdaterError.notEnoughDiskSpace(let required, let available) {
                state.lastError = "low_disk_space"
                try StateStore.saveState(state, layout: layout)
                let notice = PendingNotice(kind: "low_disk_space", releaseID: state.stagedReleaseID ?? target.releaseID, at: options.now())
                try UserStateStore.update(at: options.userStateFile) { userState in
                    if userState.pendingNotice == nil { userState.pendingNotice = notice }
                }
                options.logger?.log("activation_deferred", details: ["reason": "low disk space", "required": String(required), "available": String(available)])
                return LifecycleOutput(command: "activate", result: "deferred", state: state.phase, generation: stagedGeneration, reason: "low_disk_space")
            }
        }
        let runLock: RunLock
        do {
            runLock = try RunLock(layout: layout, mode: .exclusive)
        } catch UpdaterError.lockBusy {
            options.logger?.log("activation_deferred", details: ["reason": "run lock busy", "generation": String(stagedGeneration)])
            return LifecycleOutput(command: "activate", result: "deferred", state: state.phase, generation: stagedGeneration, reason: "run_lock_busy")
        }
        defer { _ = runLock }
        waitForLeftoverEngineProcesses(generation: activeGeneration, callerPID: callerPID)

        var activation = ActivationState(
            id: UUID().uuidString.lowercased(),
            fromGeneration: activeGeneration,
            toGeneration: stagedGeneration,
            fromEngineSerial: current.engineSerial,
            toEngineSerial: target.engineSerial,
            fromRuntimeSerial: current.runtimeSerial,
            toRuntimeSerial: target.runtimeSerial,
            releaseID: state.stagedReleaseID ?? target.releaseID,
            startedAt: options.now()
        )
        state.phase = .activating
        state.activation = activation
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("activation_started", details: ["from": String(activeGeneration), "to": String(stagedGeneration)])
        try injectFault(.beforeActivationRename)
        try switchActive(to: stagedGeneration)
        try injectFault(.afterActivationRename)
        activation.activatedAt = options.now()
        state.activation = activation
        state.phase = .probation
        state.stagedGeneration = nil
        state.stagedReleaseID = nil
        state.previousGeneration = activeGeneration
        state.availableUpdate = nil
        state.lastResult = "probation"
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("activation_completed", details: ["from": String(activeGeneration), "to": String(stagedGeneration)])
        return LifecycleOutput(command: "activate", result: "activated", state: .probation, generation: stagedGeneration, fromGeneration: activeGeneration, toGeneration: stagedGeneration, releaseID: activation.releaseID)
    }

    public func backupProfile() throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        var state = try StateStore.loadState(layout: layout)
        try recoverActivating(state: &state)
        guard state.phase != .rollingBack else {
            throw UpdaterError.invalidStore("profile backup is not allowed while state is \(state.phase.rawValue)")
        }
        let activeGeneration = try requiredActiveGenerationNumber()
        let active = try validateGeneration(activeGeneration, requireExternalCapability: false)
        let userState = try UserStateStore.load(from: options.userStateFile)
        if let activation = state.activation,
           activation.toGeneration == activeGeneration,
           activation.fromEngineSerial == activation.toEngineSerial {
            try UserStateStore.update(at: options.userStateFile) { $0.lastEngineSerial = active.engineSerial }
            return LifecycleOutput(command: "backup-profile", result: "not_needed", state: state.phase, generation: activeGeneration, reason: "runtime_only")
        }
        if userState.lastEngineSerial == active.engineSerial {
            return LifecycleOutput(command: "backup-profile", result: "not_needed", state: state.phase, generation: activeGeneration, reason: "engine_already_ran")
        }
        if let existing = userState.profileBackup,
           existing.generation == activeGeneration,
           existing.engineSerial == active.engineSerial,
           managedBackupURL(path: existing.path) != nil,
           FileManager.default.fileExists(atPath: existing.path) {
            return LifecycleOutput(command: "backup-profile", result: "present", state: state.phase, generation: activeGeneration, backupPath: existing.path)
        }
        guard state.phase == .probation, state.activation?.toGeneration == activeGeneration else {
            // Only a probation rollback can restore a backup, and a commit deletes it. Outside probation
            // a backup would have no consumer and would linger.
            try UserStateStore.update(at: options.userStateFile) { $0.lastEngineSerial = active.engineSerial }
            return LifecycleOutput(command: "backup-profile", result: "not_needed", state: state.phase, generation: activeGeneration, reason: "not_in_probation")
        }

        let runLock = try RunLock(layout: layout, mode: .exclusive)
        defer { _ = runLock }
        let profile = try resolvedProfileDirectory()
        try prepareBackupRoot()
        try removeUnmanagedBackups(referencedPath: nil)
        let fingerprint = try ProfileFingerprinter.capture(profileRoot: profile)
        let copier = ProfileTreeCopier(skipping: ProfileBackupScope.skippedPaths(under: profile))
        try preflightProfileCopy(profile: profile, copier: copier)
        let finalURL = try uniqueBackupDestination(engineName: active.engineName)
        let temporary = options.backupRoot.appendingPathComponent(".arc-alive-profile-backup-\(UUID().uuidString).tmp", isDirectory: true)
        let started = Date()
        let copied = try copyTree(from: profile, to: temporary, copier: copier)
        try injectFault(.afterBackupCopy)
        do {
            try FileManager.default.moveItem(at: temporary, to: finalURL)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        fsyncDirectory(options.backupRoot)
        let backup = ProfileBackupState(
            id: UUID().uuidString.lowercased(),
            path: finalURL.path,
            profilePath: profile.path,
            engineSerial: active.engineSerial,
            generation: activeGeneration,
            engineName: active.engineName,
            createdAt: options.now(),
            fingerprint: fingerprint
        )
        try UserStateStore.update(at: options.userStateFile) { userState in
            userState.profileBackup = backup
            userState.profileRestore = nil
            if let activation = state.activation, activation.toGeneration == activeGeneration {
                userState.lastEngineSerial = activation.fromEngineSerial
            }
        }
        options.logger?.log("profile_backup_created", details: [
            "generation": String(activeGeneration),
            "engine": String(active.engineSerial),
            "skipped": String(copied.skippedEntries),
            "fallback_copies": String(copied.copiedEntries),
            "milliseconds": String(Int(Date().timeIntervalSince(started) * 1000)),
        ])
        return LifecycleOutput(command: "backup-profile", result: "created", state: state.phase, generation: activeGeneration, backupPath: finalURL.path)
    }

    public func commit() throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        var state = try StateStore.loadState(layout: layout)
        try recoverActivating(state: &state)
        guard state.phase == .probation, var activation = state.activation else {
            return LifecycleOutput(command: "commit", result: "not_probation", state: state.phase)
        }
        guard try requiredActiveGenerationNumber() == activation.toGeneration else {
            throw UpdaterError.invalidStore("probation generation is not active")
        }
        if activation.commitStartedAt == nil {
            activation.commitStartedAt = options.now()
            state.activation = activation
            try StateStore.saveState(state, layout: layout)
        }
        try deleteBackupAfterCommit(activation: activation)
        try injectFault(.beforeCommitState)
        state.phase = .idle
        state.activation = nil
        state.previousGeneration = activation.fromGeneration
        state.lastResult = "committed"
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("probation_committed", details: ["generation": String(activation.toGeneration)])
        let pruned = try pruneStoreLocked(state: state)
        return LifecycleOutput(command: "commit", result: "committed", state: .idle, generation: activation.toGeneration, fromGeneration: activation.fromGeneration, toGeneration: activation.toGeneration, releaseID: activation.releaseID, removedGenerations: pruned.generations.count, removedEngines: pruned.engines.count, removedRuntimes: pruned.runtimes.count)
    }

    public func supervise(pid: Int32) throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        guard pid > 0 else {
            throw UpdaterError.verificationFailed("supervise requires a positive pid")
        }
        closeInheritedRunLockDescriptors()
        guard let supervisorLock = try acquireSupervisorLock(pid: pid) else {
            return LifecycleOutput(command: "supervise", result: "already_supervised", state: .probation)
        }
        return try withExtendedLifetime(supervisorLock) {
            try UserStateStore.update(at: options.userStateFile) { $0.cleanExit = false }
            var supervised: Int32? = pid
            while true {
                if let supervised {
                    while processExists(supervised) {
                        let state = try StateStore.loadState(layout: layout)
                        guard state.phase == .probation, let activation = state.activation else {
                            return LifecycleOutput(command: "supervise", result: "not_probation", state: state.phase)
                        }
                        if activation.commitStartedAt != nil {
                            return LifecycleOutput(command: "supervise", result: "commit_in_progress", state: state.phase, generation: activation.toGeneration)
                        }
                        usleep(useconds_t(max(0.01, options.pollInterval) * 1_000_000))
                    }
                }

                let exitedCleanly = try UserStateStore.update(at: options.userStateFile) { userState -> Bool in
                    defer { userState.cleanExit = false }
                    return userState.cleanExit
                }
                if exitedCleanly {
                    try resetProbationLaunchCrashes(reason: "clean_exit")
                    return LifecycleOutput(command: "supervise", result: "clean_exit", state: .probation)
                }
                if let previous = supervised, let survivor = arcProcess(excluding: previous) {
                    // A second instance that handed off to a running Arc exits without a clean-exit marker.
                    options.logger?.log("probation_supervision_moved", details: ["from": String(previous), "to": String(survivor)])
                    try writeSupervisedPID(survivor)
                    supervised = survivor
                    continue
                }

                switch try recordProbationLaunchDeath(previous: supervised ?? pid) {
                case .finished(let output):
                    return output
                case .relaunch:
                    switch try reopenArcAndFindIt(excluding: supervised ?? pid) {
                    case .found(let next):
                        try writeSupervisedPID(next)
                        supervised = next
                        continue
                    case .startedWithoutProcess:
                        if (try? RunLock(layout: layout, mode: .exclusive)) == nil {
                            options.logger?.log("probation_relaunch_unidentified", details: ["reason": "an Arc holds the run lock"])
                            return LifecycleOutput(command: "supervise", result: "handed_off", state: .probation)
                        }
                        options.logger?.log("probation_relaunch_not_seen", details: [:])
                        supervised = nil
                    case .failed:
                        if (try? RunLock(layout: layout, mode: .exclusive)) == nil {
                            options.logger?.log("probation_relaunch_unidentified", details: ["reason": "an Arc holds the run lock"])
                            return LifecycleOutput(command: "supervise", result: "handed_off", state: .probation)
                        }
                        try resetProbationLaunchCrashes(reason: "relaunch_failed")
                        return LifecycleOutput(command: "supervise", result: "relaunch_failed", state: .probation)
                    }
                }
            }
        }
    }

    private enum LaunchDeathOutcome {
        case relaunch
        case finished(LifecycleOutput)
    }

    private func recordProbationLaunchDeath(previous: Int32) throws -> LaunchDeathOutcome {
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        var state = try StateStore.loadState(layout: layout)
        guard state.phase == .probation, var activation = state.activation else {
            return .finished(LifecycleOutput(command: "supervise", result: "not_probation", state: state.phase))
        }
        guard activation.commitStartedAt == nil else {
            return .finished(LifecycleOutput(command: "supervise", result: "commit_in_progress", state: state.phase, generation: activation.toGeneration))
        }
        activation.launchCrashes += 1
        state.activation = activation
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("probation_launch_died", details: ["generation": String(activation.toGeneration), "attempt": String(activation.launchCrashes)])
        if activation.launchCrashes < 2 {
            return .relaunch
        }
        let rollback = RollbackState(
            id: UUID().uuidString.lowercased(),
            fromGeneration: activation.toGeneration,
            toGeneration: activation.fromGeneration,
            releaseID: activation.releaseID,
            reason: "two_launches_died",
            startedAt: options.now()
        )
        state.phase = .rollingBack
        state.rollback = rollback
        try StateStore.saveState(state, layout: layout)
        try performRollbackLocked(state: &state, rollback: rollback)
        do {
            try openArcWithRetry(excluding: previous)
        } catch {
            options.logger?.log("rollback_reopen_failed", details: ["error": String(describing: error)])
        }
        return .finished(LifecycleOutput(command: "supervise", result: "rolled_back", state: .idle, generation: rollback.toGeneration, fromGeneration: rollback.fromGeneration, toGeneration: rollback.toGeneration, releaseID: rollback.releaseID, reason: rollback.reason))
    }

    private func resetProbationLaunchCrashes(reason: String) throws {
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        var state = try StateStore.loadState(layout: layout)
        guard state.phase == .probation, var activation = state.activation, activation.launchCrashes != 0 else { return }
        activation.launchCrashes = 0
        state.activation = activation
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("probation_launch_crash_count_reset", details: ["generation": String(activation.toGeneration), "reason": reason])
    }

    private var supervisorLockFile: URL { layout.stagingDirectory.appendingPathComponent("supervise.lock") }
    private var supervisedPIDFile: URL { layout.stagingDirectory.appendingPathComponent("supervise.pid") }

    /// One supervisor at a time. A second call for the pid already supervised (the gate runs again after
    /// the re-exec, or in the Arc a supervisor reopened) returns nil; a call for another pid waits for the
    /// current supervisor to finish.
    private func acquireSupervisorLock(pid: Int32) throws -> BlockingFileLock? {
        try StoreValidator.createDirectory(layout.stagingDirectory, mode: 0o700)
        let deadline = options.now().addingTimeInterval(options.supervisorHandoffTimeout)
        while true {
            do {
                let lock = try BlockingFileLock(url: supervisorLockFile, blocking: false)
                try writeSupervisedPID(pid)
                return lock
            } catch UpdaterError.lockBusy {
                if readSupervisedPID() == pid || options.now() >= deadline {
                    return nil
                }
                usleep(useconds_t(max(0.01, options.pollInterval) * 1_000_000))
            }
        }
    }

    private func writeSupervisedPID(_ pid: Int32) throws {
        try AtomicFileWriter.write(Data("\(pid)\n".utf8), to: supervisedPIDFile, mode: 0o600)
    }

    private func readSupervisedPID() -> Int32? {
        guard let data = try? Data(contentsOf: supervisedPIDFile) else { return nil }
        return Int32(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private enum ArcLaunchMethod: String {
        case injected
        case openPath = "open_path"
        case openApplication = "open_app"
        case posixSpawn = "posix_spawn"
    }

    private enum RelaunchSearchResult {
        case found(Int32)
        case startedWithoutProcess
        case failed
    }

    private enum RelaunchAttemptResult {
        case found(Int32)
        case startedWithoutProcess
        case failed(Error)
    }

    /// A relaunch that dies at engine load lives for milliseconds, so the scan runs while each launcher is
    /// still working. LaunchServices can transiently refuse a relaunch after a crash, so failures retry for
    /// a bounded interval before the death is excused instead of being carried forward.
    private func reopenArcAndFindIt(excluding previous: Int32) throws -> RelaunchSearchResult {
        let retryDeadline = options.now().addingTimeInterval(options.relaunchRetryTimeout)
        var round = 0
        var delayIndex = 0
        while true {
            round += 1
            for method in relaunchMethods(round: round) {
                if let running = arcProcess(excluding: previous) {
                    options.logger?.log("probation_relaunch_attempt", details: ["method": "none", "round": String(round), "outcome": "already_running", "pid": String(running)])
                    return .found(running)
                }
                let result = scanRelaunch(method: method, excluding: previous)
                var details = ["method": method.rawValue, "round": String(round)]
                switch result {
                case .found(let pid):
                    details["outcome"] = "found"
                    details["pid"] = String(pid)
                    options.logger?.log("probation_relaunch_attempt", details: details)
                    return .found(pid)
                case .startedWithoutProcess:
                    details["outcome"] = "started_no_process"
                    options.logger?.log("probation_relaunch_attempt", details: details)
                    return .startedWithoutProcess
                case .failed(let error):
                    details["outcome"] = "failed"
                    details["error"] = String(describing: error)
                    options.logger?.log("probation_relaunch_attempt", details: details)
                }
            }
            guard options.now() < retryDeadline || (options.openArc == nil && round < 3) else {
                options.logger?.log("probation_relaunch_failed", details: ["rounds": String(round)])
                return .failed
            }
            let delays = options.relaunchRetryDelays.isEmpty ? [0.5] : options.relaunchRetryDelays
            let delay = max(0.01, delays[min(delayIndex, delays.count - 1)])
            options.logger?.log("probation_relaunch_backoff", details: ["round": String(round), "seconds": String(delay)])
            usleep(useconds_t(delay * 1_000_000))
            delayIndex += 1
        }
    }

    private func openArcWithRetry(excluding previous: Int32?) throws {
        let retryDeadline = options.now().addingTimeInterval(options.relaunchRetryTimeout)
        var round = 0
        var lastError: Error = POSIXError(.EIO)
        while true {
            round += 1
            for method in relaunchMethods(round: round) {
                if arcProcess(excluding: previous ?? 0) != nil { return }
                do {
                    _ = try openArcApplication(method: method)
                    return
                } catch {
                    lastError = error
                    options.logger?.log("arc_open_attempt_failed", details: ["method": method.rawValue, "round": String(round), "error": String(describing: error)])
                }
            }
            guard options.now() < retryDeadline else { throw lastError }
            let delays = options.relaunchRetryDelays.isEmpty ? [0.5] : options.relaunchRetryDelays
            usleep(useconds_t(max(0.01, delays[min(round - 1, delays.count - 1)]) * 1_000_000))
        }
    }

    private func relaunchMethods(round: Int) -> [ArcLaunchMethod] {
        if options.openArc != nil { return [.injected] }
        var methods: [ArcLaunchMethod] = [.openPath]
        if round >= 2 { methods.append(.openApplication) }
        if round >= 3 { methods.append(.posixSpawn) }
        return methods
    }

    private func scanRelaunch(method: ArcLaunchMethod, excluding previous: Int32) -> RelaunchAttemptResult {
        let attempt = ArcOpenAttempt { try self.openArcApplication(method: method) }
        attempt.start()
        let scanInterval = useconds_t(min(max(0.005, options.pollInterval), 0.02) * 1_000_000)
        var found: Int32?
        var deadline: Date?
        while true {
            if found == nil { found = arcProcess(excluding: previous) }
            if deadline == nil, attempt.finished {
                if let error = attempt.error {
                    if let found { return .found(found) }
                    return .failed(error)
                }
                if method == .posixSpawn, let pid = attempt.processID {
                    return .found(pid)
                }
                deadline = options.now().addingTimeInterval(options.relaunchAppearanceTimeout)
            }
            if let found, deadline != nil { return .found(found) }
            if let deadline, options.now() >= deadline { return .startedWithoutProcess }
            usleep(scanInterval)
        }
    }

    private func arcProcess(excluding previous: Int32) -> Int32? {
        if let findArcProcess = options.findArcProcess {
            return findArcProcess(previous)
        }
        let executable = Self.realPath(Bundle(url: options.arcApplication)?.executableURL
            ?? options.arcApplication.appendingPathComponent("Contents/MacOS/Arc"))
        var pids = [Int32](repeating: 0, count: 16_384)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        for candidate in pids.prefix(Int(count)) where candidate > 0 && candidate != previous {
            var info = proc_bsdinfo()
            guard proc_pidinfo(candidate, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize, info.pbi_uid == getuid() else { continue }
            guard proc_pidpath(candidate, &path, UInt32(path.count)) > 0 else { continue }
            if String(cString: path) == executable { return candidate }
        }
        return nil
    }

    private static func realPath(_ url: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if realpath(url.path, &buffer) != nil {
            return String(cString: buffer)
        }
        return url.standardizedFileURL.path
    }

    /// A supervisor started by Arc before its re-exec can inherit the shared run.lock descriptor. Holding it
    /// would make the supervisor's own exclusive lock for a rollback fail once Arc has died.
    private func closeInheritedRunLockDescriptors() {
        var lockStatus = stat()
        guard lstat(layout.runLockFile.path, &lockStatus) == 0,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else { return }
        for entry in entries {
            guard let descriptor = Int32(entry), descriptor > 2 else { continue }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else { continue }
            if status.st_dev == lockStatus.st_dev, status.st_ino == lockStatus.st_ino {
                close(descriptor)
            }
        }
    }

    public func rollback(reopen: Bool = false) throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        var state = try StateStore.loadState(layout: layout)
        let rollback: RollbackState
        if state.phase == .rollingBack, let existing = state.rollback {
            rollback = existing
        } else {
            let activeGeneration = try requiredActiveGenerationNumber()
            let previousGeneration: Int?
            let releaseID: String?
            if let activation = state.activation {
                guard activation.commitStartedAt == nil else {
                    return LifecycleOutput(command: "rollback", result: "commit_in_progress", state: state.phase, generation: activation.toGeneration, releaseID: activation.releaseID, ok: false)
                }
                previousGeneration = activation.fromGeneration
                releaseID = activation.releaseID
            } else {
                previousGeneration = state.previousGeneration
                releaseID = try? validateGeneration(activeGeneration, requireExternalCapability: false).releaseID
            }
            guard let targetGeneration = previousGeneration, targetGeneration != activeGeneration else {
                return LifecycleOutput(command: "rollback", result: "no_rollback_generation", state: state.phase, generation: activeGeneration)
            }
            _ = try validateGeneration(targetGeneration, requireExternalCapability: false)
            rollback = RollbackState(
                id: UUID().uuidString.lowercased(),
                fromGeneration: activeGeneration,
                toGeneration: targetGeneration,
                releaseID: releaseID,
                reason: "manual",
                startedAt: options.now()
            )
            state.phase = .rollingBack
            state.rollback = rollback
            try StateStore.saveState(state, layout: layout)
        }
        try performRollbackLocked(state: &state, rollback: rollback)
        if reopen {
            try openArcApplication()
        }
        return LifecycleOutput(command: "rollback", result: "rolled_back", state: .idle, generation: rollback.toGeneration, fromGeneration: rollback.fromGeneration, toGeneration: rollback.toGeneration, releaseID: rollback.releaseID, reason: rollback.reason)
    }

    public func relaunch(waitPID: Int32) throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        guard waitPID > 0 else {
            throw UpdaterError.verificationFailed("relaunch requires a positive pid")
        }
        try StoreValidator.createDirectory(layout.stagingDirectory, mode: 0o700)
        let requestURL = layout.stagingDirectory.appendingPathComponent("relaunch-request.json")
        let lockURL = layout.stagingDirectory.appendingPathComponent("relaunch.lock")
        let request = RelaunchRequest(id: UUID().uuidString.lowercased(), waitPID: waitPID, startedAt: options.now())
        try writeRelaunchRequest(request, to: requestURL)
        let lock = try BlockingFileLock(url: lockURL)
        defer { _ = lock }
        guard (try? readRelaunchRequest(from: requestURL))??.id == request.id else {
            return LifecycleOutput(command: "relaunch", result: "superseded", reason: "replaced")
        }
        let deadline = options.now().addingTimeInterval(options.relaunchTimeout)
        while processExists(waitPID) {
            if (try? readRelaunchRequest(from: requestURL))??.id != request.id {
                return LifecycleOutput(command: "relaunch", result: "superseded", reason: "replaced")
            }
            if options.now() >= deadline {
                return LifecycleOutput(command: "relaunch", result: "timed_out", reason: "wait_pid_still_running", ok: false)
            }
            usleep(useconds_t(max(0.01, options.pollInterval) * 1_000_000))
        }
        if (try? readRelaunchRequest(from: requestURL))??.id != request.id {
            return LifecycleOutput(command: "relaunch", result: "superseded", reason: "replaced")
        }
        let requestedAt = options.now()
        try UserStateStore.update(at: options.userStateFile) { $0.relaunchRequestedAt = requestedAt }
        try openArcWithRetry(excluding: waitPID)
        return LifecycleOutput(command: "relaunch", result: "relaunched")
    }

    public func cleanup() throws -> LifecycleOutput {
        _ = try validatedStoreMetadata()
        let updateLock = try UpdateLock(layout: layout)
        defer { _ = updateLock }
        let state = try StateStore.loadState(layout: layout)
        guard state.phase != .activating && state.phase != .rollingBack else {
            throw UpdaterError.invalidStore("cleanup is not safe while state is \(state.phase.rawValue)")
        }
        let pruned = try pruneStoreLocked(state: state)
        let pendingRestore = (try? UserStateStore.load(from: options.userStateFile))?.profileRestore
        removeFailedProfileCopies(parent: profileParentDirectory(), olderThan: options.now().addingTimeInterval(-Self.failedProfileRetention), keeping: pendingRestore)
        options.logger?.log("cleanup_completed", details: [
            "generations": String(pruned.generations.count),
            "engines": String(pruned.engines.count),
            "runtimes": String(pruned.runtimes.count)
        ])
        return LifecycleOutput(command: "cleanup", result: "cleaned", state: state.phase, removedGenerations: pruned.generations.count, removedEngines: pruned.engines.count, removedRuntimes: pruned.runtimes.count)
    }

    private func validatedStoreMetadata() throws -> StoreMetadata {
        let uid = getuid()
        try StoreValidator.validate(layout: layout, uid: uid)
        let metadata = try StateStore.loadMetadata(layout: layout)
        guard metadata.ownerUID == uid else {
            throw UpdaterError.notOwner("store.json names uid \(metadata.ownerUID), current uid is \(uid)")
        }
        return metadata
    }

    private func recoverActivating(state: inout UpdateState) throws {
        guard state.phase == .activating else { return }
        guard let activation = state.activation else {
            throw UpdaterError.corruptState("activating state is missing its activation record")
        }
        if (try? requiredActiveGenerationNumber()) == activation.toGeneration {
            var recovered = activation
            recovered.activatedAt = recovered.activatedAt ?? options.now()
            state.activation = recovered
            state.phase = .probation
            state.stagedGeneration = nil
            state.stagedReleaseID = nil
            state.previousGeneration = activation.fromGeneration
            try StateStore.saveState(state, layout: layout)
            options.logger?.log("activation_recovered", details: ["result": "probation", "generation": String(activation.toGeneration)])
        } else {
            state.phase = .staged
            state.stagedGeneration = activation.toGeneration
            state.stagedReleaseID = activation.releaseID
            state.activation = nil
            try StateStore.saveState(state, layout: layout)
            options.logger?.log("activation_recovered", details: ["result": "staged", "generation": String(activation.toGeneration)])
        }
    }

    private func performRollbackLocked(state: inout UpdateState, rollback: RollbackState) throws {
        let runLock = try RunLock(layout: layout, mode: .exclusive)
        defer { _ = runLock }
        let targetMetadata = try validateGeneration(rollback.toGeneration, requireExternalCapability: false)
        let activation = state.activation
        // The profile is restored before Active moves back: if the restore fails, the newer engine stays
        // active on its own profile instead of the older engine opening a profile it cannot read.
        try restoreOrDiscardProfileBackup(activation: activation, targetMetadata: targetMetadata)
        let activeGeneration = try requiredActiveGenerationNumber()
        if activeGeneration != rollback.toGeneration {
            try injectFault(.beforeRollbackRename)
            try switchActive(to: rollback.toGeneration)
            try injectFault(.afterRollbackRename)
        }
        quarantineFailedSerials(state: &state, activation: activation, rollback: rollback)
        let notice = PendingNotice(kind: "rollback", releaseID: rollback.releaseID, at: options.now())
        try UserStateStore.update(at: options.userStateFile) { userState in
            userState.pendingNotice = notice
            userState.cleanExit = false
        }
        state.phase = .idle
        state.activation = nil
        state.rollback = nil
        state.previousGeneration = nil
        state.stagedGeneration = nil
        state.stagedReleaseID = nil
        state.availableUpdate = nil
        state.retryAttempt = 0
        state.nextRetryAt = nil
        state.lastResult = "rollback"
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        try removeRolledBackArtifacts(generation: rollback.fromGeneration, state: state)
        try removeUnmanagedBackups(referencedPath: nil)
        options.logger?.log("rollback_completed", details: ["from": String(rollback.fromGeneration), "to": String(rollback.toGeneration), "reason": rollback.reason])
    }

    private func restoreOrDiscardProfileBackup(activation: ActivationState?, targetMetadata: GenerationMetadata) throws {
        let userState = try UserStateStore.load(from: options.userStateFile)
        if let backup = userState.profileBackup,
           let activation,
           backup.generation == activation.toGeneration,
           backup.engineSerial == activation.toEngineSerial {
            let backupURL = managedBackupURL(path: backup.path)
            let backupExists = backupURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            if backupExists, let backupURL {
                let profile = URL(fileURLWithPath: backup.profilePath, isDirectory: true).standardizedFileURL
                let currentFingerprint = FileManager.default.fileExists(atPath: profile.path) ? try? ProfileFingerprinter.capture(profileRoot: profile) : nil
                if currentFingerprint == backup.fingerprint {
                    try removeBackupDirectory(at: backupURL)
                    try UserStateStore.update(at: options.userStateFile) { $0.profileBackup = nil }
                } else {
                    try restoreProfileBackup(backup, backupURL: backupURL, pendingRestore: userState.profileRestore)
                }
            } else {
                try UserStateStore.update(at: options.userStateFile) { userState in
                    userState.profileBackup = nil
                    userState.profileRestore = nil
                }
            }
        }
        try UserStateStore.update(at: options.userStateFile) { userState in
            userState.lastEngineSerial = targetMetadata.engineSerial
            userState.cleanExit = false
        }
    }

    private func persistRestore(_ restore: ProfileRestoreState) throws {
        try UserStateStore.update(at: options.userStateFile) { $0.profileRestore = restore }
    }

    private func restoreProfileBackup(_ backup: ProfileBackupState, backupURL: URL, pendingRestore: ProfileRestoreState?) throws {
        let profile = URL(fileURLWithPath: backup.profilePath, isDirectory: true).standardizedFileURL
        let parent = profile.deletingLastPathComponent()
        var restore = pendingRestore ?? ProfileRestoreState(
            backupPath: backupURL.path,
            profilePath: profile.path,
            temporaryPath: parent.appendingPathComponent(".arc-alive-profile-restore-\(UUID().uuidString).tmp", isDirectory: true).path,
            asidePath: uniqueFailedProfileDestination(parent: parent).path
        )
        try persistRestore(restore)
        let backupURL = URL(fileURLWithPath: restore.backupPath, isDirectory: true)
        let profileURL = URL(fileURLWithPath: restore.profilePath, isDirectory: true)
        let temporaryURL = URL(fileURLWithPath: restore.temporaryPath, isDirectory: true)
        let asideURL = URL(fileURLWithPath: restore.asidePath, isDirectory: true)
        try validateRestorePath(temporaryURL, parent: parent, prefix: ".arc-alive-profile-restore-")
        try validateRestorePath(asideURL, parent: parent, prefix: "Arc profile from failed update ")

        if !restore.copyComplete {
            if FileManager.default.fileExists(atPath: temporaryURL.path) {
                try FileManager.default.removeItem(at: temporaryURL)
            }
            try copyTree(from: backupURL, to: temporaryURL, copier: ProfileTreeCopier(skipping: []))
            restore.copyComplete = true
            try persistRestore(restore)
        }

        if !restore.currentMovedAside {
            if FileManager.default.fileExists(atPath: profileURL.path) {
                try FileManager.default.moveItem(at: profileURL, to: asideURL)
            }
            restore.currentMovedAside = true
            try persistRestore(restore)
            try injectFault(.afterProfileMovedAside)
        }

        if !restore.restored {
            if FileManager.default.fileExists(atPath: temporaryURL.path) {
                if FileManager.default.fileExists(atPath: profileURL.path) {
                    let extraAside = uniqueFailedProfileDestination(parent: parent)
                    options.logger?.log("profile_restore_destination_reappeared", details: ["aside": extraAside.lastPathComponent])
                    try FileManager.default.moveItem(at: profileURL, to: extraAside)
                }
                try FileManager.default.moveItem(at: temporaryURL, to: profileURL)
            } else if !FileManager.default.fileExists(atPath: profileURL.path) {
                throw UpdaterError.missingFile("restored profile copy is missing at \(temporaryURL.path)")
            }
            restore.restored = true
            try persistRestore(restore)
        }
        removeEngineCaches()

        if FileManager.default.fileExists(atPath: backupURL.path) {
            try removeBackupDirectory(at: backupURL)
        }
        try UserStateStore.update(at: options.userStateFile) { userState in
            userState.profileBackup = nil
            userState.profileRestore = nil
        }
        removeFailedProfileCopies(parent: parent, olderThan: options.now().addingTimeInterval(-Self.failedProfileRetention), keeping: nil)
    }

    private func deleteBackupAfterCommit(activation: ActivationState) throws {
        let userState = try UserStateStore.load(from: options.userStateFile)
        if let backup = userState.profileBackup,
           backup.generation == activation.toGeneration,
           backup.engineSerial == activation.toEngineSerial,
           let backupURL = managedBackupURL(path: backup.path),
           FileManager.default.fileExists(atPath: backupURL.path) {
            try removeBackupDirectory(at: backupURL)
        }
        try UserStateStore.update(at: options.userStateFile) { userState in
            userState.profileBackup = nil
            userState.profileRestore = nil
            userState.lastEngineSerial = activation.toEngineSerial
            userState.cleanExit = false
        }
        try removeUnmanagedBackups(referencedPath: nil)
        removeFailedProfileCopies(parent: profileParentDirectory(), olderThan: nil, keeping: nil)
    }

    private func quarantineFailedSerials(state: inout UpdateState, activation: ActivationState?, rollback: RollbackState) {
        var engineSerial: UInt64?
        var runtimeSerial: UInt64?
        if let activation {
            if activation.toEngineSerial != activation.fromEngineSerial { engineSerial = activation.toEngineSerial }
            if activation.toRuntimeSerial != activation.fromRuntimeSerial { runtimeSerial = activation.toRuntimeSerial }
        } else if let from = try? validateGeneration(rollback.fromGeneration, requireExternalCapability: false),
                  let to = try? validateGeneration(rollback.toGeneration, requireExternalCapability: false) {
            if from.engineSerial != to.engineSerial { engineSerial = from.engineSerial }
            if from.runtimeSerial != to.runtimeSerial { runtimeSerial = from.runtimeSerial }
        }
        if let engineSerial, !state.quarantinedEngineSerials.contains(engineSerial) {
            state.quarantinedEngineSerials.append(engineSerial)
            state.quarantinedEngineSerials.sort()
            options.logger?.log("engine_quarantined", details: ["serial": String(engineSerial), "reason": rollback.reason])
        }
        if let runtimeSerial, !state.quarantinedRuntimeSerials.contains(runtimeSerial) {
            state.quarantinedRuntimeSerials.append(runtimeSerial)
            state.quarantinedRuntimeSerials.sort()
            options.logger?.log("runtime_quarantined", details: ["serial": String(runtimeSerial), "reason": rollback.reason])
        }
    }

    private func pruneStoreLocked(state: UpdateState) throws -> (generations: [Int], engines: [UInt64], runtimes: [UInt64]) {
        let activeGeneration = try requiredActiveGenerationNumber()
        var keepGenerations = Set<Int>([activeGeneration])
        if let previous = state.previousGeneration { keepGenerations.insert(previous) }
        if let staged = state.stagedGeneration { keepGenerations.insert(staged) }
        if let activation = state.activation {
            keepGenerations.insert(activation.fromGeneration)
            keepGenerations.insert(activation.toGeneration)
        }
        if let rollback = state.rollback {
            keepGenerations.insert(rollback.fromGeneration)
            keepGenerations.insert(rollback.toGeneration)
        }
        if let transaction = state.transaction {
            keepGenerations.insert(transaction.generation)
        }

        var removedGenerations: [Int] = []
        let generationNames = (try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path)) ?? []
        for name in generationNames {
            guard let number = Int(name), !keepGenerations.contains(number) else { continue }
            let url = layout.generationDirectory(number)
            try removeStoreDirectory(url, parent: layout.generationsDirectory)
            removedGenerations.append(number)
        }

        var referencedEngines = Set<UInt64>()
        var referencedRuntimes = Set<UInt64>()
        if let transaction = state.transaction {
            referencedEngines.insert(transaction.targetEngineSerial)
            referencedRuntimes.insert(transaction.targetRuntimeSerial)
        }
        var scanComplete = true
        let remainingNames = (try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path)) ?? []
        for name in remainingNames where Int(name) != nil {
            let metadataURL = layout.generationsDirectory.appendingPathComponent(name).appendingPathComponent("generation.json")
            if let metadata = try? StateStore.loadGenerationMetadata(at: metadataURL) {
                referencedEngines.insert(metadata.engineSerial)
                referencedRuntimes.insert(metadata.runtimeSerial)
            } else {
                scanComplete = false
            }
        }
        var removedEngines: [UInt64] = []
        var removedRuntimes: [UInt64] = []
        if scanComplete {
            let engineNames = (try? FileManager.default.contentsOfDirectory(atPath: layout.enginesDirectory.path)) ?? []
            for name in engineNames {
                guard let serial = UInt64(name), !referencedEngines.contains(serial) else { continue }
                try removeStoreDirectory(layout.engineDirectory(serial: serial), parent: layout.enginesDirectory)
                removedEngines.append(serial)
            }
            let runtimeNames = (try? FileManager.default.contentsOfDirectory(atPath: layout.runtimesDirectory.path)) ?? []
            for name in runtimeNames {
                guard let serial = UInt64(name), !referencedRuntimes.contains(serial) else { continue }
                try removeStoreDirectory(layout.runtimeDirectory(serial: serial), parent: layout.runtimesDirectory)
                removedRuntimes.append(serial)
            }
        }
        return (removedGenerations.sorted(), removedEngines.sorted(), removedRuntimes.sorted())
    }

    /// The failed generation's folder stays until the next commit prunes it: new generation numbers are
    /// the highest existing one plus one, and a reused number would look like the failed activation again.
    private func removeRolledBackArtifacts(generation: Int, state: UpdateState) throws {
        guard try requiredActiveGenerationNumber() != generation, state.stagedGeneration != generation else { return }
        let metadataURL = layout.generationDirectory(generation).appendingPathComponent("generation.json")
        guard let failed = try? StateStore.loadGenerationMetadata(at: metadataURL) else { return }
        var referencedEngines = Set<UInt64>()
        var referencedRuntimes = Set<UInt64>()
        if let transaction = state.transaction {
            referencedEngines.insert(transaction.targetEngineSerial)
            referencedRuntimes.insert(transaction.targetRuntimeSerial)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path)
        for name in names where Int(name) != nil && Int(name) != generation {
            let url = layout.generationsDirectory.appendingPathComponent(name).appendingPathComponent("generation.json")
            guard let metadata = try? StateStore.loadGenerationMetadata(at: url) else { return }
            referencedEngines.insert(metadata.engineSerial)
            referencedRuntimes.insert(metadata.runtimeSerial)
        }
        if !referencedEngines.contains(failed.engineSerial) {
            try removeStoreDirectory(layout.engineDirectory(serial: failed.engineSerial), parent: layout.enginesDirectory)
        }
        if !referencedRuntimes.contains(failed.runtimeSerial) {
            try removeStoreDirectory(layout.runtimeDirectory(serial: failed.runtimeSerial), parent: layout.runtimesDirectory)
        }
    }

    private func removeStoreDirectory(_ url: URL, parent: URL) throws {
        let standardized = url.standardizedFileURL
        guard standardized.deletingLastPathComponent().path == parent.standardizedFileURL.path else {
            throw UpdaterError.invalidStore("refusing to remove path outside its store directory: \(url.path)")
        }
        var status = stat()
        guard lstat(standardized.path, &status) == 0 else { return }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw UpdaterError.invalidStore("managed store path is not a real directory: \(url.path)")
        }
        try FileManager.default.removeItem(at: standardized)
    }

    private func activeGenerationNumber() throws -> Int? {
        var status = stat()
        guard lstat(layout.activeLink.path, &status) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard status.st_mode & S_IFMT == S_IFLNK else {
            throw UpdaterError.invalidStore("Active is not a symlink")
        }
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
        guard target.hasPrefix("Generations/") else {
            throw UpdaterError.invalidStore("Active points outside Generations")
        }
        let suffix = String(target.dropFirst("Generations/".count))
        guard !suffix.isEmpty, !suffix.contains("/"), let number = Int(suffix), number > 0 else {
            throw UpdaterError.invalidStore("Active has invalid target \(target)")
        }
        return number
    }

    private func requiredActiveGenerationNumber() throws -> Int {
        guard let number = try activeGenerationNumber() else {
            throw UpdaterError.invalidStore("Active is missing")
        }
        return number
    }

    private func activationManifestURLs(state: UpdateState) -> [String] {
        if let override = options.manifestURLs, !override.isEmpty { return override }
        if let stored = state.channels[options.channel]?.manifestURLs, !stored.isEmpty {
            return UpdaterOptions.appendingCompiledInManifestURLs(to: stored, channel: options.channel)
        }
        return UpdateEndpoints.compiledInManifestURLs(channel: options.channel)
    }

    // Runs inside the launch gate, which blocks Arc's start: the whole refresh is held to
    // activationRefreshBudget whatever the URL count, retries or a server trickling bytes.
    private func refreshManifestBeforeActivation(state: inout UpdateState, generation: Int) throws {
        guard options.allowsActivationManifestRefresh else { return }
        let urls = activationManifestURLs(state: state)
        guard !urls.isEmpty else { return }
        if let lastNetwork = state.lastNetworkCheckAt,
           options.now().timeIntervalSince(lastNetwork) < options.automaticMinimumInterval {
            options.logger?.log("activation_manifest_refresh_skipped", details: ["reason": "one_hour_rule", "generation": String(generation)])
            return
        }
        state.lastNetworkCheckAt = options.now()
        try StateStore.saveState(state, layout: layout)
        let budget = max(options.activationRefreshBudget, 0.1)
        let deadline = Date().addingTimeInterval(budget)
        var http = options.http
        http.requestTimeout = min(http.requestTimeout, budget)
        http.retryDelays = []
        let callerCancelled = http.isCancelled
        http.isCancelled = { callerCancelled() || Date() >= deadline }
        let client = HTTPClient(options: http)
        let box = ActivationFetchBox()
        let semaphore = DispatchSemaphore(value: 0)
        let cacheFile = layout.manifestCacheFile
        let channel = options.channel
        let task = Task {
            do {
                box.finish(.success(try await client.fetchManifest(urls: urls, cacheFile: cacheFile, channel: channel)))
            } catch {
                box.finish(.failure(error))
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + budget + 0.5) == .timedOut {
            task.cancel()
            options.logger?.log("activation_manifest_refresh_failed", details: ["generation": String(generation), "error": "time limit of \(budget) s reached"])
            return
        }
        let fetched: FetchedData
        switch box.result {
        case .success(let data)?:
            fetched = data
        case .failure(let error)?:
            options.logger?.log("activation_manifest_refresh_failed", details: ["generation": String(generation), "error": String(describing: error)])
            return
        case nil:
            return
        }
        do {
            let channelState = state.channels[options.channel] ?? ChannelTrustState()
            let verified = try ManifestVerifier(rootKeys: options.rootKeys).verify(
                envelopeData: fetched.data,
                context: VerificationContext(
                    now: options.now(),
                    channel: options.channel,
                    highestAcceptedManifestSerial: channelState.highestManifestSerial,
                    highestAcceptedDelegationVersion: channelState.highestDelegationVersion
                )
            )
            client.recordAcceptedManifest(fetched, cacheFile: layout.manifestCacheFile, channel: options.channel)
            var updated = channelState
            updated.highestManifestSerial = max(updated.highestManifestSerial, verified.manifest.serial)
            updated.highestDelegationVersion = max(updated.highestDelegationVersion, verified.delegation.version)
            updated.lastAcceptedManifestAt = options.now()
            updated.manifestURLs = verified.manifest.manifestURLs
            state.channels[options.channel] = updated
            try StateStore.saveState(state, layout: layout)
            options.logger?.log("activation_manifest_refreshed", details: ["generation": String(generation), "serial": String(verified.manifest.serial)])
        } catch {
            options.logger?.log("activation_manifest_refresh_rejected", details: ["generation": String(generation), "error": String(describing: error)])
        }
    }

    private func verifiedCachedManifestForActivation(state: UpdateState) -> VerifiedManifest? {
        let urls = activationManifestURLs(state: state)
        guard let first = urls.first else { return nil }
        let client = HTTPClient(options: options.http)
        guard let cached = client.cachedManifest(url: first, cacheFile: layout.manifestCacheFile, channel: options.channel) else { return nil }
        let channelState = state.channels[options.channel] ?? ChannelTrustState()
        return try? ManifestVerifier(rootKeys: options.rootKeys).verify(
            envelopeData: cached.data,
            context: VerificationContext(
                now: options.now(),
                channel: options.channel,
                highestAcceptedManifestSerial: channelState.highestManifestSerial,
                highestAcceptedDelegationVersion: channelState.highestDelegationVersion
            )
        )
    }

    private struct ActivationRefusal {
        let serial: UInt64
        let quarantineEngine: Bool
    }

    // Only serials the staged generation would newly bring in count; a hold on what already
    // runs is the check path's business. Holds can be lifted, so only a rollback source is
    // quarantined, as the check path does.
    private func activationRefusal(state: UpdateState, target: GenerationMetadata, current: GenerationMetadata) -> ActivationRefusal? {
        guard let verified = verifiedCachedManifestForActivation(state: state) else { return nil }
        let manifest = verified.manifest
        let newEngine = target.engineSerial != current.engineSerial ? target.engineSerial : nil
        let newRuntime = target.runtimeSerial != current.runtimeSerial ? target.runtimeSerial : nil
        if let newEngine, manifest.rollback?.from == newEngine {
            return ActivationRefusal(serial: newEngine, quarantineEngine: true)
        }
        if let newEngine, manifest.holds.contains(newEngine) {
            return ActivationRefusal(serial: newEngine, quarantineEngine: false)
        }
        if let newRuntime, manifest.holds.contains(newRuntime) {
            return ActivationRefusal(serial: newRuntime, quarantineEngine: false)
        }
        return nil
    }

    private func discardRefusedGenerationForActivation(_ number: Int, refusal: ActivationRefusal, metadata: GenerationMetadata, state: inout UpdateState) throws {
        if refusal.quarantineEngine, !state.quarantinedEngineSerials.contains(refusal.serial) {
            state.quarantinedEngineSerials.append(refusal.serial)
            state.quarantinedEngineSerials.sort()
            options.logger?.log("engine_quarantined", details: ["serial": String(refusal.serial), "reason": "remote_rollback"])
        }
        state.phase = .idle
        state.stagedGeneration = nil
        state.stagedReleaseID = nil
        state.availableUpdate = nil
        state.lastResult = "no_update"
        state.lastError = "held"
        try StateStore.saveState(state, layout: layout)
        try? FileManager.default.removeItem(at: layout.generationDirectory(number))
        discardActivationArtifactIfUnreferenced(kind: .engine, serial: metadata.engineSerial)
        discardActivationArtifactIfUnreferenced(kind: .runtime, serial: metadata.runtimeSerial)
        options.logger?.log("held_staged_generation_discarded", details: ["generation": String(number), "serial": String(refusal.serial), "at": "activation"])
    }

    private func discardActivationArtifactIfUnreferenced(kind: ArtifactKind, serial: UInt64) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path) else { return }
        for name in names where Int(name) != nil {
            let generation = layout.generationsDirectory.appendingPathComponent(name)
            guard let metadata = try? StateStore.loadGenerationMetadata(at: generation.appendingPathComponent("generation.json")) else { continue }
            if kind == .engine, metadata.engineSerial == serial { return }
            if kind == .runtime, metadata.runtimeSerial == serial { return }
        }
        let directory = kind == .engine ? layout.engineDirectory(serial: serial) : layout.runtimeDirectory(serial: serial)
        try? FileManager.default.removeItem(at: directory)
    }

    private func validateGeneration(_ number: Int, requireExternalCapability: Bool) throws -> GenerationMetadata {
        guard number > 0 else {
            throw UpdaterError.invalidStore("invalid generation \(number)")
        }
        let directory = layout.generationDirectory(number)
        try requireRealOwnedDirectory(directory, parent: layout.generationsDirectory)
        let metadata = try StateStore.loadGenerationMetadata(at: directory.appendingPathComponent("generation.json"))
        let engineLink = directory.appendingPathComponent("ArcCore.framework")
        let runtimeLink = directory.appendingPathComponent("Runtime")
        try requireSymlink(engineLink, target: "../../Engines.noindex/\(metadata.engineSerial)/ArcCore.framework")
        try requireSymlink(runtimeLink, target: "../../Runtimes/\(metadata.runtimeSerial)")
        let engineDirectory = layout.engineDirectory(serial: metadata.engineSerial)
        let runtimeDirectory = layout.runtimeDirectory(serial: metadata.runtimeSerial)
        try requireRealOwnedDirectory(engineDirectory, parent: layout.enginesDirectory)
        try requireRealOwnedDirectory(runtimeDirectory, parent: layout.runtimesDirectory)
        if requireExternalCapability {
            let framework = engineDirectory.appendingPathComponent("ArcCore.framework", isDirectory: true)
            guard ArtifactVerifier.supportsExternalFrameworks(framework) else {
                throw UpdaterError.verificationFailed("generation \(number) does not declare ArcAliveExternalFramework")
            }
        }
        return metadata
    }

    private func requireRealOwnedDirectory(_ url: URL, parent: URL) throws {
        guard url.standardizedFileURL.deletingLastPathComponent().path == parent.standardizedFileURL.path else {
            throw UpdaterError.invalidStore("\(url.path) is outside its expected store directory")
        }
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            throw UpdaterError.missingFile(url.path)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw UpdaterError.invalidStore("\(url.path) is not a real directory")
        }
        guard status.st_uid == getuid() else {
            throw UpdaterError.notOwner("\(url.path) is owned by uid \(status.st_uid)")
        }
        guard status.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            throw UpdaterError.invalidStore("\(url.path) is writable by other users")
        }
    }

    private func requireSymlink(_ url: URL, target expected: String) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            throw UpdaterError.missingFile(url.path)
        }
        guard status.st_mode & S_IFMT == S_IFLNK else {
            throw UpdaterError.invalidStore("\(url.path) is not a symlink")
        }
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        guard target == expected else {
            throw UpdaterError.invalidStore("\(url.path) points at \(target), expected \(expected)")
        }
    }

    private func switchActive(to generation: Int) throws {
        let temporary = layout.root.appendingPathComponent(".Active.\(UUID().uuidString).tmp")
        try FileUtilities.removeItemIfExists(at: temporary)
        try FileManager.default.createSymbolicLink(atPath: temporary.path, withDestinationPath: "Generations/\(generation)")
        if rename(temporary.path, layout.activeLink.path) != 0 {
            let number = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: number) ?? .EIO)
        }
        fsyncDirectory(layout.root)
    }

    static func leftoverProcessLineMatches(_ line: Substring, needles: [String], excludedPIDs: Set<Int32>) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let space = trimmed.firstIndex(of: " "), let pid = Int32(trimmed[..<space]) else { return false }
        if excludedPIDs.contains(pid) { return false }
        return needles.contains { line.contains($0) }
    }

    private func parentProcessID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let parent = Int32(info.pbi_ppid)
        return parent > 0 ? parent : nil
    }

    private func processChain(startingAt pid: Int32?) -> Set<Int32> {
        var result: Set<Int32> = []
        var current = pid
        while let pid = current, pid > 1, !result.contains(pid) {
            result.insert(pid)
            current = parentProcessID(pid)
        }
        return result
    }

    private func waitForLeftoverEngineProcesses(generation: Int, callerPID: Int32?) {
        let generationPath = layout.generationDirectory(generation).resolvingSymlinksInPath().path
        guard let metadata = try? StateStore.loadGenerationMetadata(at: layout.generationDirectory(generation).appendingPathComponent("generation.json")) else { return }
        let enginePath = layout.engineDirectory(serial: metadata.engineSerial).path
        let shellPath = options.arcApplication.standardizedFileURL.path + "/Contents/"
        let needles = [generationPath, enginePath, shellPath]
        let excluded = processChain(startingAt: callerPID).union(processChain(startingAt: getpid()))
        let deadline = options.now().addingTimeInterval(10)
        while options.now() < deadline {
            let result = try? ProcessRunner.run(URL(fileURLWithPath: "/bin/ps"), arguments: ["-axo", "pid=,comm="], timeout: 2)
            let matches = result?.stdout.split(separator: "\n").contains { line in
                Self.leftoverProcessLineMatches(line, needles: needles, excludedPIDs: excluded)
            } ?? false
            if !matches { return }
            usleep(200_000)
        }
        options.logger?.log("activation_leftover_processes_timeout", details: ["generation": String(generation)])
    }

    private func resolvedProfileDirectory() throws -> URL {
        let url = options.profileDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var status = stat()
        guard stat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw UpdaterError.missingFile(options.profileDirectory.path)
        }
        return url
    }

    private func prepareBackupRoot() throws {
        let root = options.backupRoot.standardizedFileURL
        var status = stat()
        if lstat(root.path, &status) == 0 {
            guard status.st_mode & S_IFMT == S_IFDIR else {
                throw UpdaterError.invalidStore("profile backup root is not a real directory")
            }
        } else {
            guard errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lstat(root.path, &status)
        }
        guard status.st_uid == getuid() else {
            throw UpdaterError.notOwner("profile backup root is owned by uid \(status.st_uid)")
        }
        guard status.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            throw UpdaterError.invalidStore("profile backup root is writable by other users")
        }
        chmod(root.path, 0o700)
    }

    private func preflightProfileBackup() throws {
        guard let profile = try? resolvedProfileDirectory() else { return }
        try prepareBackupRoot()
        try preflightProfileCopy(profile: profile, copier: ProfileTreeCopier(skipping: ProfileBackupScope.skippedPaths(under: profile)))
    }

    private func preflightProfileCopy(profile: URL, copier: ProfileTreeCopier) throws {
        let clones = options.cloneSupported?(profile) ?? volumeSupportsClone(profile: profile)
        guard !clones else { return }
        let size = try copier.size(of: profile)
        let required = size + 64 * 1024 * 1024
        let available = options.availableCapacity?(options.backupRoot) ?? FileUtilities.volumeAvailableCapacity(at: options.backupRoot)
        guard available >= required else {
            throw UpdaterError.notEnoughDiskSpace(required: required, available: available)
        }
    }

    private func volumeSupportsClone(profile: URL) -> Bool {
        guard let source = firstRegularFile(under: profile) else { return true }
        let probe = options.backupRoot.appendingPathComponent(".clone-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: probe) }
        return copyfile(source.path, probe.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0
    }

    private func firstRegularFile(under root: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return nil }
        while let relative = enumerator.nextObject() as? String {
            let url = root.appendingPathComponent(relative)
            var status = stat()
            if lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG {
                return url
            }
        }
        return nil
    }

    @discardableResult
    private func copyTree(from source: URL, to destination: URL, copier: ProfileTreeCopier) throws -> ProfileTreeCopier.Result {
        try FileUtilities.removeItemIfExists(at: destination)
        return try copier.copy(from: source, to: destination)
    }

    /// The disk caches Chromium keeps outside the profile were migrated by the newer engine, and
    /// the restored profile is about to run on the older one.
    private func removeEngineCaches() {
        guard let cacheRoot = options.engineCacheDirectory?.standardizedFileURL else { return }
        var removed = 0
        for relative in ProfileBackupScope.skippedPaths(under: cacheRoot).sorted() {
            do {
                try FileManager.default.removeItem(at: cacheRoot.appendingPathComponent(relative))
                removed += 1
            } catch {
                options.logger?.log("engine_cache_removal_failed", details: ["path": relative, "error": String(describing: error)])
            }
        }
        if removed > 0 {
            options.logger?.log("engine_caches_removed", details: ["count": String(removed)])
        }
    }

    private func uniqueBackupDestination(engineName: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let date = formatter.string(from: options.now())
        let sanitized = engineName.replacingOccurrences(of: "/", with: "-")
        let base = "Arc profile backup \(date) before \(sanitized)"
        for index in 1...100 {
            let name = index == 1 ? base : "\(base) \(index)"
            let url = options.backupRoot.appendingPathComponent(name, isDirectory: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        throw UpdaterError.invalidStore("cannot choose a unique profile backup name")
    }

    private func uniqueFailedProfileDestination(parent: URL) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = "\(Self.failedProfilePrefix)\(formatter.string(from: options.now()))"
        for index in 1...100 {
            let name = index == 1 ? base : "\(base) \(index)"
            let url = parent.appendingPathComponent(name, isDirectory: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return parent.appendingPathComponent("\(base) \(UUID().uuidString)", isDirectory: true)
    }

    private func validateRestorePath(_ url: URL, parent: URL, prefix: String) throws {
        guard url.standardizedFileURL.deletingLastPathComponent().path == parent.standardizedFileURL.path,
              url.lastPathComponent.hasPrefix(prefix) else {
            throw UpdaterError.invalidStore("unsafe profile restore path \(url.path)")
        }
    }

    private func managedBackupURL(path: String) -> URL? {
        let root = options.backupRoot.standardizedFileURL
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard url.deletingLastPathComponent().path == root.path,
              url.lastPathComponent.hasPrefix("Arc profile backup ") else { return nil }
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return nil }
        guard status.st_mode & S_IFMT == S_IFDIR else { return nil }
        return url
    }

    private func removeBackupDirectory(at url: URL) throws {
        guard let managed = managedBackupURL(path: url.path) else {
            throw UpdaterError.invalidStore("refusing to remove non-backup path \(url.path)")
        }
        try FileManager.default.removeItem(at: managed)
    }

    private func removeUnmanagedBackups(referencedPath: String?) throws {
        guard FileManager.default.fileExists(atPath: options.backupRoot.path),
              let names = try? FileManager.default.contentsOfDirectory(atPath: options.backupRoot.path) else { return }
        for name in names {
            let isTemporary = name.hasPrefix(".arc-alive-profile-backup-") || name.hasPrefix(".clone-probe-")
            let isUpdateBackup = name.hasPrefix("Arc profile backup ")
            guard isTemporary || isUpdateBackup else { continue }
            let url = options.backupRoot.appendingPathComponent(name, isDirectory: true)
            if let referencedPath, url.standardizedFileURL.path == URL(fileURLWithPath: referencedPath).standardizedFileURL.path {
                continue
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static let failedProfilePrefix = "Arc profile from failed update "
    private static let restoreTemporaryPrefix = ".arc-alive-profile-restore-"

    private func profileParentDirectory() -> URL {
        let profile = (try? resolvedProfileDirectory()) ?? options.profileDirectory.standardizedFileURL
        return profile.deletingLastPathComponent()
    }

    private func removeFailedProfileCopies(parent: URL, olderThan cutoff: Date?, keeping pending: ProfileRestoreState?) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let pendingPaths = Set([pending?.asidePath, pending?.temporaryPath].compactMap { $0 })
        for name in names {
            let isAside = name.hasPrefix(Self.failedProfilePrefix)
            let isTemporary = name.hasPrefix(Self.restoreTemporaryPrefix)
            guard isAside || isTemporary else { continue }
            let url = parent.appendingPathComponent(name, isDirectory: true)
            guard !pendingPaths.contains(url.path) else { continue }
            if isAside, let cutoff {
                let stamp = String(name.dropFirst(Self.failedProfilePrefix.count).prefix(17))
                guard let date = formatter.date(from: stamp), date < cutoff else { continue }
            }
            var status = stat()
            guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil {
                options.logger?.log("failed_profile_copy_removed", details: ["name": name])
            }
        }
    }

    private func processExists(_ pid: Int32) -> Bool {
        if let processExists = options.processExists {
            return processExists(pid)
        }
        guard kill(pid, 0) == 0 else { return errno == EPERM }
        // kill(2) succeeds on an unreaped zombie; proc_pidinfo does not.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) <= 0, errno == ESRCH { return false }
        return true
    }

    @discardableResult
    private func openArcApplication(method: ArcLaunchMethod = .openPath) throws -> Int32? {
        if let openArc = options.openArc {
            try openArc()
            return nil
        }
        if method == .posixSpawn {
            return try spawnArcExecutable()
        }
        let arguments = method == .openApplication ? ["-a", options.arcApplication.path] : [options.arcApplication.path]
        let result = try ProcessRunner.run(options.openExecutable, arguments: arguments, timeout: 15)
        guard result.status == 0 else {
            throw UpdaterError.processFailed(path: options.openExecutable.path, status: result.status, stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private func spawnArcExecutable() throws -> Int32 {
        let executable = (Bundle(url: options.arcApplication)?.executableURL
            ?? options.arcApplication.appendingPathComponent("Contents/MacOS/Arc")).resolvingSymlinksInPath()
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw POSIXError(.ENOENT)
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var noSignals = sigset_t()
        var allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        sigdelset(&allSignals, SIGKILL)
        sigdelset(&allSignals, SIGSTOP)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        Self.disclaimResponsibility(&attributes)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        var pid = pid_t()
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable.path), nil]
        let status = posix_spawn(&pid, executable.path, &actions, &attributes, &argv, environ)
        free(argv[0])
        guard status == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO)
        }
        let child = pid
        Thread {
            var exitStatus: Int32 = 0
            while waitpid(child, &exitStatus, 0) < 0, errno == EINTR {}
        }.start()
        return child
    }

    /// Without this, TCC attributes the spawned Arc to the supervisor's responsible process (the Arc that
    /// died), as LaunchServices would not. Chromium's base::LaunchProcess uses the same private call.
    private static func disclaimResponsibility(_ attributes: inout posix_spawnattr_t?) {
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return }
        _ = unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1)
    }

    private func writeRelaunchRequest(_ request: RelaunchRequest, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try AtomicFileWriter.write(encoder.encode(request), to: url, mode: 0o600)
    }

    private func readRelaunchRequest(from url: URL) throws -> RelaunchRequest? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RelaunchRequest.self, from: Data(contentsOf: url))
    }

    private func fsyncDirectory(_ url: URL) {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
        if descriptor >= 0 {
            fsync(descriptor)
            close(descriptor)
        }
    }

    private func injectFault(_ point: FaultPoint) throws {
        if crashFaultPoint == point {
            throw SimulatedCrash(point: point)
        }
    }
}

private final class ArcOpenAttempt: @unchecked Sendable {
    private let body: () throws -> Int32?
    private let lock = NSLock()
    private var done = false
    private var failure: Error?
    private var spawnedProcess: Int32?

    init(_ body: @escaping () throws -> Int32?) {
        self.body = body
    }

    func start() {
        Thread {
            var thrown: Error?
            var spawned: Int32?
            do { spawned = try self.body() } catch { thrown = error }
            self.lock.lock()
            self.spawnedProcess = spawned
            self.failure = thrown
            self.done = true
            self.lock.unlock()
        }.start()
    }

    var finished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    var processID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return spawnedProcess
    }
}

private final class ActivationFetchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<FetchedData, Error>?

    func finish(_ result: Result<FetchedData, Error>) {
        lock.lock()
        stored = result
        lock.unlock()
    }

    var result: Result<FetchedData, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
