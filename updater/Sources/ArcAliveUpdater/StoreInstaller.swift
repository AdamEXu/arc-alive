import Foundation
import Darwin
import ArcAliveUpdateCore

public struct InstallOptions {
    public var runtimePayload: URL
    public var seedManifest: URL
    public var arcBuild: UInt64
    public var shellFormat: Int
    public var channel: String
    public var manifestURLs: [String]?
    public var offline: Bool
    public var rootKeys: [Ed25519PublicKey]
    public var http: HTTPClientOptions
    public var verificationTools: VerificationTools
    public var logger: UpdateLogger?
    public var now: () -> Date

    public init(
        runtimePayload: URL,
        seedManifest: URL,
        arcBuild: UInt64,
        shellFormat: Int = 2,
        channel: String = "stable",
        manifestURLs: [String]? = nil,
        offline: Bool = false,
        rootKeys: [Ed25519PublicKey] = TrustAnchors.production,
        http: HTTPClientOptions = HTTPClientOptions(),
        verificationTools: VerificationTools = VerificationTools(),
        logger: UpdateLogger? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.runtimePayload = runtimePayload
        self.seedManifest = seedManifest
        self.arcBuild = arcBuild
        self.shellFormat = shellFormat
        self.channel = channel
        self.manifestURLs = manifestURLs
        self.offline = offline
        self.rootKeys = rootKeys
        self.http = http
        self.verificationTools = verificationTools
        self.logger = logger
        self.now = now
    }
}

public struct InstallResult: Codable, Equatable, Sendable {
    public var schema: Int
    public var command: String
    public var ok: Bool
    public var result: String
    public var store: String
    public var generation: Int
    public var engineSerial: UInt64
    public var runtimeSerial: UInt64
    public var releaseID: String

    public init(result: String, store: String, generation: Int, engineSerial: UInt64, runtimeSerial: UInt64, releaseID: String) {
        schema = 1
        command = "install"
        ok = true
        self.result = result
        self.store = store
        self.generation = generation
        self.engineSerial = engineSerial
        self.runtimeSerial = runtimeSerial
        self.releaseID = releaseID
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case command
        case ok
        case result
        case store
        case generation
        case engineSerial = "engine_serial"
        case runtimeSerial = "runtime_serial"
        case releaseID = "release_id"
    }
}

public final class StoreInstaller {
    public let layout: StoreLayout
    public var options: InstallOptions

    public init(storeRoot: URL, options: InstallOptions) {
        layout = StoreLayout(root: storeRoot)
        self.options = options
    }

    public func install() async throws -> InstallResult {
        let createdStoreRoot = try prepareStore()
        do {
            var metadata = try loadOrCreateMetadata()
            if let active = try activeGenerationResult() {
                if metadata.arcBuild != options.arcBuild {
                    let lock = try UpdateLock(layout: layout)
                    defer { withExtendedLifetime(lock) {} }
                    metadata.arcBuild = options.arcBuild
                    try StateStore.saveMetadata(metadata, layout: layout)
                }
                options.logger?.log("install_already_present", details: ["generation": String(active.generation)])
                return active
            }
            let lock = try UpdateLock(layout: layout)
            defer { withExtendedLifetime(lock) {} }

            var state = loadStateForInstall()
            let chosen = try await chooseManifest(channelState: state.channels[options.channel] ?? ChannelTrustState(), installID: metadata.installID)
            let verified = chosen.verified
            let candidate = chosen.candidate
            try await installRuntime(candidate.runtime)
            try await installEngine(candidate.engine)
            let generation = try writeGeneration(candidate: candidate)
            try createRunLockIfMissing()
            try activate(generation: generation)
            metadata.shellFormat = options.shellFormat
            metadata.arcBuild = options.arcBuild
            try StateStore.saveMetadata(metadata, layout: layout)
            var channelState = state.channels[options.channel] ?? ChannelTrustState()
            channelState.highestManifestSerial = max(channelState.highestManifestSerial, verified.manifest.serial)
            channelState.highestDelegationVersion = max(channelState.highestDelegationVersion, verified.delegation.version)
            channelState.lastAcceptedManifestAt = options.now()
            channelState.manifestURLs = verified.manifest.manifestURLs
            state.channels[options.channel] = channelState
            try StateStore.saveState(state, layout: layout)
            let result = InstallResult(
                result: "installed",
                store: layout.root.path,
                generation: generation,
                engineSerial: candidate.engine.serial,
                runtimeSerial: candidate.runtime.serial,
                releaseID: candidate.release.id
            )
            options.logger?.log("install_completed", details: [
                "generation": String(generation),
                "engine": String(candidate.engine.serial),
                "runtime": String(candidate.runtime.serial)
            ])
            return result
        } catch {
            if let createdStoreRoot {
                removeCreatedStoreRootIfUnchanged(createdStoreRoot)
            }
            throw error
        }
    }

    private struct StoreRootIdentity {
        var device: dev_t
        var inode: UInt64
    }

    private func prepareStore() throws -> StoreRootIdentity? {
        let created = try createStoreRoot()
        do {
            try StoreValidator.validate(layout: layout, uid: getuid())
            try StoreValidator.createDirectory(layout.generationsDirectory)
            try StoreValidator.createDirectory(layout.enginesDirectory)
            try StoreValidator.createDirectory(layout.runtimesDirectory)
            try StoreValidator.createDirectory(layout.stagingDirectory, mode: 0o700)
            try StoreValidator.validate(layout: layout, uid: getuid())
            return created
        } catch {
            if let created {
                removeCreatedStoreRootIfUnchanged(created)
            }
            throw error
        }
    }

    private func removeCreatedStoreRootIfUnchanged(_ identity: StoreRootIdentity) {
        var status = stat()
        guard lstat(layout.root.path, &status) == 0,
              status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == getuid(),
              status.st_dev == identity.device,
              UInt64(status.st_ino) == identity.inode else { return }
        try? FileManager.default.removeItem(at: layout.root)
    }

    // /Users/Shared is world-writable: another account can race us to the name,
    // so an existing entry is never chmod-ed by path, only validated.
    private func createStoreRoot() throws -> StoreRootIdentity? {
        let path = layout.root.path
        if mkdir(path, 0o700) != 0 {
            guard errno == EEXIST else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return nil
        }
        var createdStatus = stat()
        guard lstat(path, &createdStatus) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let identity = StoreRootIdentity(device: createdStatus.st_dev, inode: UInt64(createdStatus.st_ino))
        var completed = false
        defer {
            if !completed { removeCreatedStoreRootIfUnchanged(identity) }
        }
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard fchmod(descriptor, StoreValidator.directoryMode) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard status.st_dev == identity.device, UInt64(status.st_ino) == identity.inode else {
            throw UpdaterError.invalidStore("store root changed during creation")
        }
        completed = true
        return identity
    }

    private func loadStateForInstall() -> UpdateState {
        do {
            return try StateStore.loadState(layout: layout)
        } catch {
            options.logger?.log("install_state_reset", details: ["error": String(describing: error)])
            return UpdateState()
        }
    }

    private func createRunLockIfMissing() throws {
        let descriptor = open(layout.runLockFile.path, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        close(descriptor)
    }

    private func loadOrCreateMetadata() throws -> StoreMetadata {
        if FileManager.default.fileExists(atPath: layout.storeFile.path) {
            let metadata = try StateStore.loadMetadata(layout: layout)
            guard metadata.ownerUID == getuid() else {
                throw UpdaterError.notOwner("store.json names uid \(metadata.ownerUID), current uid is \(getuid())")
            }
            guard metadata.shellFormat == options.shellFormat else {
                throw UpdaterError.invalidStore("store shell format \(metadata.shellFormat) does not match \(options.shellFormat)")
            }
            return metadata
        }
        return StoreMetadata(ownerUID: getuid(), installID: UUID().uuidString.lowercased(), shellFormat: options.shellFormat, arcBuild: options.arcBuild)
    }

    private func activeGenerationResult() throws -> InstallResult? {
        guard FileManager.default.fileExists(atPath: layout.storeFile.path),
              FileManager.default.fileExists(atPath: layout.activeLink.path) else { return nil }
        let active = layout.activeLink.resolvingSymlinksInPath()
        let metadataFile = active.appendingPathComponent("generation.json")
        guard FileManager.default.fileExists(atPath: metadataFile.path),
              let metadata = try? StateStore.loadGenerationMetadata(at: metadataFile),
              let number = Int(active.lastPathComponent) else { return nil }
        let shellTargets = [
            layout.activeLink.appendingPathComponent("ArcCore.framework/Versions/A/ArcCore"),
            layout.activeLink.appendingPathComponent("Runtime/ArcKeepAlive.dylib")
        ]
        if let missing = shellTargets.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            options.logger?.log("install_active_generation_broken", details: ["generation": String(number), "missing": missing.path])
            return nil
        }
        return InstallResult(
            result: "already_installed",
            store: layout.root.path,
            generation: number,
            engineSerial: metadata.engineSerial,
            runtimeSerial: metadata.runtimeSerial,
            releaseID: metadata.releaseID ?? ""
        )
    }

    private struct AcceptedManifest {
        var verified: VerifiedManifest
        var fetched: FetchedData
    }

    private struct ChosenManifest {
        var verified: VerifiedManifest
        var candidate: UpdateCandidate
    }

    // A live manifest must be strictly newer than the seed, so a replayed old
    // manifest cannot roll a fresh install back below what the installer ships.
    private func chooseManifest(channelState: ChannelTrustState, installID: String) async throws -> ChosenManifest {
        let verifier = ManifestVerifier(rootKeys: options.rootKeys)
        let context = VerificationContext(
            now: options.now(),
            channel: options.channel,
            highestAcceptedManifestSerial: channelState.highestManifestSerial,
            highestAcceptedDelegationVersion: channelState.highestDelegationVersion
        )
        var seed: AcceptedManifest?
        var seedError: Error?
        do {
            let data = try Data(contentsOf: options.seedManifest)
            seed = AcceptedManifest(
                verified: try verifier.verify(envelopeData: data, context: context),
                fetched: FetchedData(url: options.seedManifest.absoluteURL, data: data, etag: nil, notModified: false)
            )
        } catch {
            seedError = error
            options.logger?.log("install_seed_manifest_rejected", details: ["error": String(describing: error)])
        }
        let seedCandidate = seed.flatMap { try? evaluate($0.verified.manifest, installID: installID, kind: .manual) }

        var live: AcceptedManifest?
        var liveProblem: String
        var liveError: Error?
        if options.offline {
            liveProblem = "offline"
        } else {
            do {
                let fetched = try await liveHTTPClient().fetchManifest(urls: manifestURLs(), cacheFile: layout.manifestCacheFile, channel: options.channel)
                let verified = try verifier.verify(envelopeData: fetched.data, context: context)
                if let seed, verified.manifest.serial <= seed.verified.manifest.serial {
                    liveProblem = "live serial \(verified.manifest.serial) is not newer than seed serial \(seed.verified.manifest.serial)"
                } else {
                    live = AcceptedManifest(verified: verified, fetched: fetched)
                    liveProblem = ""
                }
            } catch {
                liveError = error
                liveProblem = "live manifest unusable: \(error)"
            }
        }

        if let live {
            let manifest = live.verified.manifest
            let noSeedFallback = seedCandidate.map { manifest.holds.contains($0.engine.serial) || manifest.holds.contains($0.runtime.serial) } ?? true
            // With a usable seed to fall back on, a staged live release reaches
            // new installs in the same rollout cohort as automatic updates.
            do {
                let candidate = try evaluate(manifest, installID: installID, kind: noSeedFallback ? .manual : .automatic)
                return accept(live, candidate: candidate, source: "live", reason: seed.map { "live serial \(manifest.serial) is newer than seed serial \($0.verified.manifest.serial)" } ?? "seed manifest unusable")
            } catch {
                guard !noSeedFallback else { throw error }
                liveProblem = "live serial \(manifest.serial) offers nothing to this install: \(error)"
            }
        }
        guard let seed else {
            throw liveError ?? seedError ?? UpdaterError.verificationFailed("no usable manifest")
        }
        let candidate = try seedCandidate ?? evaluate(seed.verified.manifest, installID: installID, kind: .manual)
        return accept(seed, candidate: candidate, source: "seed", reason: liveProblem)
    }

    private func accept(_ manifest: AcceptedManifest, candidate: UpdateCandidate, source: String, reason: String) -> ChosenManifest {
        options.logger?.log("install_manifest_chosen", details: [
            "source": source,
            "serial": String(manifest.verified.manifest.serial),
            "release": candidate.release.id,
            "engine": String(candidate.engine.serial),
            "runtime": String(candidate.runtime.serial),
            "reason": reason.split(whereSeparator: \.isNewline).joined(separator: " ")
        ])
        HTTPClient(options: options.http).recordAcceptedManifest(manifest.fetched, cacheFile: layout.manifestCacheFile, channel: options.channel)
        return ChosenManifest(verified: manifest.verified, candidate: candidate)
    }

    private func manifestURLs() -> [String] {
        if let overrides = options.manifestURLs, !overrides.isEmpty {
            return overrides
        }
        return UpdateEndpoints.compiledInManifestURLs(channel: options.channel)
    }

    private func liveHTTPClient() -> HTTPClient {
        var http = options.http
        http.requestTimeout = min(http.requestTimeout, 10)
        http.retryDelays = Array(http.retryDelays.prefix(1))
        return HTTPClient(options: http)
    }

    private func evaluate(_ manifest: ManifestPayload, installID: String, kind: CheckKind) throws -> UpdateCandidate {
        let macVersion = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let context = ClientContext(
            channel: options.channel,
            installID: installID,
            checkKind: kind,
            installedEngineSerial: 0,
            installedEngineChromium: "0.0.0.0",
            installedRuntimeSerial: 0,
            shellFormat: options.shellFormat,
            arcBuild: options.arcBuild,
            architecture: architecture,
            macOSVersion: "\(macVersion.majorVersion).\(macVersion.minorVersion).\(macVersion.patchVersion)"
        )
        switch UpdateEvaluator.evaluate(manifest: manifest, context: context) {
        case .update(let candidate):
            return candidate
        case .noUpdate(let reason):
            throw UpdaterError.verificationFailed("manifest does not offer an installable release: \(reason)")
        case .rollback:
            throw UpdaterError.verificationFailed("manifest does not offer an installable release")
        }
    }

    private func installRuntime(_ runtime: RuntimeDescriptor) async throws {
        let finalDirectory = layout.runtimeDirectory(serial: runtime.serial)
        var displaced: URL?
        if FileManager.default.fileExists(atPath: finalDirectory.path) {
            do {
                try verifyRuntimeDirectory(finalDirectory, runtime: runtime)
                return
            } catch {
                options.logger?.log("install_runtime_replaced", details: ["serial": String(runtime.serial), "error": String(describing: error)])
                displaced = try displace(finalDirectory)
            }
        }
        do {
            let parent = finalDirectory.deletingLastPathComponent()
            try StoreValidator.createDirectory(parent)
            let temporary = parent.appendingPathComponent(".runtime-\(runtime.serial)-\(UUID().uuidString)", isDirectory: true)
            do {
                try verifyRuntimeDirectory(options.runtimePayload, runtime: runtime)
                try FileManager.default.copyItem(at: options.runtimePayload, to: temporary)
            } catch {
                options.logger?.log("install_runtime_download", details: ["serial": String(runtime.serial), "payload_error": String(describing: error)])
                try? FileManager.default.removeItem(at: temporary)
                try await downloadRuntime(runtime, to: temporary)
            }
            do {
                try FileUtilities.sanitizeExtractedTree(at: temporary)
                try verifyRuntimeDirectory(temporary, runtime: runtime)
                try FileManager.default.moveItem(at: temporary, to: finalDirectory)
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
        } catch {
            restore(displaced, to: finalDirectory)
            throw error
        }
        if let displaced { try? FileManager.default.removeItem(at: displaced) }
    }

    // When the chosen manifest is newer than the installer, its runtime is not
    // the one in the installer's Payload.
    private func downloadRuntime(_ runtime: RuntimeDescriptor, to destination: URL) async throws {
        let pin = AssetPin(asset: runtime.asset)
        let transactionDirectory = layout.stagingDirectory.appendingPathComponent("install-runtime-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: transactionDirectory) }
        let partFile = transactionDirectory.appendingPathComponent("runtime.zip.part")
        try await HTTPClient(options: options.http).downloadAsset(pin: pin, partFile: partFile)
        let extractDirectory = transactionDirectory.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileUtilities.extractZip(partFile, into: extractDirectory, expectedUnpackedBytes: pin.unpackedSize)
        try verifyRuntimeDirectory(extractDirectory, runtime: runtime)
        try FileManager.default.moveItem(at: extractDirectory, to: destination)
    }

    private func displace(_ directory: URL) throws -> URL {
        let target = layout.stagingDirectory.appendingPathComponent("displaced-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: target)
        return target
    }

    private func restore(_ displaced: URL?, to directory: URL) {
        guard let displaced, !FileManager.default.fileExists(atPath: directory.path) else { return }
        try? FileManager.default.moveItem(at: displaced, to: directory)
    }

    private func verifyRuntimeDirectory(_ directory: URL, runtime: RuntimeDescriptor) throws {
        let pin = AssetPin(asset: runtime.asset)
        if options.verificationTools.verifyCodeSignatures {
            try ArtifactVerifier.verifyExtractedRuntime(root: directory, pin: pin, serial: runtime.serial)
        } else {
            try ArtifactVerifier.verifyTree(root: directory, pin: pin, kind: .runtime, serial: runtime.serial)
        }
    }

    private func installEngine(_ engine: EngineDescriptor) async throws {
        let finalDirectory = layout.engineDirectory(serial: engine.serial)
        let pin = AssetPin(asset: engine.asset)
        var displaced: URL?
        if FileManager.default.fileExists(atPath: finalDirectory.path) {
            do {
                _ = try ArtifactVerifier.verifyExtractedEngine(root: finalDirectory, pin: pin, serial: engine.serial, tools: options.verificationTools)
                if FileManager.default.fileExists(atPath: finalDirectory.appendingPathComponent("engine.json").path) { return }
                try writeEngineMetadata(engine, in: finalDirectory)
                return
            } catch {
                options.logger?.log("install_engine_replaced", details: ["serial": String(engine.serial), "error": String(describing: error)])
                displaced = try displace(finalDirectory)
            }
        }
        do {
            try await downloadEngine(engine, pin: pin, into: finalDirectory)
        } catch {
            restore(displaced, to: finalDirectory)
            throw error
        }
        if let displaced { try? FileManager.default.removeItem(at: displaced) }
    }

    private func downloadEngine(_ engine: EngineDescriptor, pin: AssetPin, into finalDirectory: URL) async throws {
        let transactionDirectory = layout.stagingDirectory.appendingPathComponent("install-engine-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: transactionDirectory) }
        let partFile = transactionDirectory.appendingPathComponent("engine.zip.part")
        let client = HTTPClient(options: options.http)
        try await client.downloadAsset(pin: pin, partFile: partFile)
        let extractDirectory = transactionDirectory.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileUtilities.extractZip(partFile, into: extractDirectory, expectedUnpackedBytes: pin.unpackedSize)
        let framework = try ArtifactVerifier.verifyExtractedEngine(root: extractDirectory, pin: pin, serial: engine.serial, tools: options.verificationTools)

        let parent = finalDirectory.deletingLastPathComponent()
        try StoreValidator.createDirectory(parent)
        let temporary = parent.appendingPathComponent(".engine-\(engine.serial)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: framework, to: temporary.appendingPathComponent("ArcCore.framework", isDirectory: true))
        do {
            try FileManager.default.moveItem(at: temporary, to: finalDirectory)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        try writeEngineMetadata(engine, in: finalDirectory)
    }

    private func writeEngineMetadata(_ engine: EngineDescriptor, in finalDirectory: URL) throws {
        let metadata: [String: Any] = [
            "serial": engine.serial,
            "name": engine.name,
            "chromium": engine.chromium,
            "arch": engine.architectures.map(\.rawValue),
            "min_macos": engine.minimumMacOS,
            "same_profile_as": engine.sameProfileAs,
            "external_framework": true
        ]
        try AtomicFileWriter.write(JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]), to: finalDirectory.appendingPathComponent("engine.json"))
    }

    private func writeGeneration(candidate: UpdateCandidate) throws -> Int {
        let number = try nextGenerationNumber()
        let finalDirectory = layout.generationDirectory(number)
        let temporary = layout.stagingDirectory.appendingPathComponent("generation-\(number)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileUtilities.replaceSymlink(
            at: temporary.appendingPathComponent("ArcCore.framework"),
            target: "../../Engines.noindex/\(candidate.engine.serial)/ArcCore.framework"
        )
        try FileUtilities.replaceSymlink(
            at: temporary.appendingPathComponent("Runtime"),
            target: "../../Runtimes/\(candidate.runtime.serial)"
        )
        let display = ReleaseDisplayMetadata(release: candidate.release)
        try StateStore.saveGenerationMetadata(
            GenerationMetadata(
                engineSerial: candidate.engine.serial,
                engineName: candidate.engine.name,
                engineChromium: candidate.engine.chromium,
                runtimeSerial: candidate.runtime.serial,
                runtimeVersion: candidate.runtime.version,
                releaseID: candidate.release.id,
                releaseBuild: display.build,
                releaseTitle: display.title,
                critical: candidate.release.critical,
                createdAt: options.now()
            ),
            at: temporary.appendingPathComponent("generation.json")
        )
        try AtomicFileWriter.write(Data((display.notesHTML ?? "").utf8), to: temporary.appendingPathComponent("release-notes.html"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporary.path)
        do {
            try FileManager.default.moveItem(at: temporary, to: finalDirectory)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return number
    }

    private func activate(generation: Int) throws {
        let lockDescriptor = open(layout.runLockFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard lockDescriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(lockDescriptor) }
        guard flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw UpdaterError.lockBusy
        }
        let temporary = layout.root.appendingPathComponent(".Active.\(UUID().uuidString).tmp")
        try FileUtilities.removeItemIfExists(at: temporary)
        try FileManager.default.createSymbolicLink(atPath: temporary.path, withDestinationPath: "Generations/\(generation)")
        if rename(temporary.path, layout.activeLink.path) != 0 {
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func nextGenerationNumber() throws -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path)) ?? []
        return (names.compactMap(Int.init).max() ?? 0) + 1
    }
}
