import Foundation
import ArcAliveUpdateCore

public struct UpdaterOptions {
    public var channel: String
    public var manifestURLs: [String]?
    public var rootKeys: [Ed25519PublicKey]
    public var http: HTTPClientOptions
    public var verificationTools: VerificationTools
    public var backoffDelays: [TimeInterval]
    public var logger: UpdateLogger?
    public var now: () -> Date

    public init(
        channel: String = "stable",
        manifestURLs: [String]? = nil,
        rootKeys: [Ed25519PublicKey] = TrustAnchors.production,
        http: HTTPClientOptions = HTTPClientOptions(),
        verificationTools: VerificationTools = VerificationTools(),
        backoffDelays: [TimeInterval] = [3_600, 21_600, 86_400],
        logger: UpdateLogger? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.channel = channel
        self.manifestURLs = manifestURLs
        self.rootKeys = rootKeys
        self.http = http
        self.verificationTools = verificationTools
        self.backoffDelays = backoffDelays
        self.logger = logger
        self.now = now
    }

    public func resolvedManifestURLs() -> [String] {
        if let manifestURLs, !manifestURLs.isEmpty { return manifestURLs }
        return [
            "https://arc.axu.dev/v1/\(channel).json",
            "https://raw.githubusercontent.com/AdamEXu/arc-keepalive/main/docs/update/v1/\(channel).json"
        ]
    }
}

public enum FaultPoint: String, Equatable, Sendable {
    case afterDownload
    case afterExtraction
    case beforeGenerationRename
    case afterGenerationRename
}

struct SimulatedCrash: Error, Equatable {
    let point: FaultPoint
}

public struct CheckOutcome: Codable, Equatable, Sendable {
    public var schema: Int
    public var command: String
    public var ok: Bool
    public var result: String
    public var state: String
    public var releaseID: String?
    public var engineSerial: UInt64?
    public var runtimeSerial: UInt64?
    public var generation: Int?
    public var reason: String?
    public var error: String?

    public init(result: String, state: HelperPhase, releaseID: String? = nil, engineSerial: UInt64? = nil, runtimeSerial: UInt64? = nil, generation: Int? = nil, reason: String? = nil, error: String? = nil, ok: Bool = true) {
        schema = 1
        command = "check"
        self.ok = ok
        self.result = result
        self.state = state.rawValue
        self.releaseID = releaseID
        self.engineSerial = engineSerial
        self.runtimeSerial = runtimeSerial
        self.generation = generation
        self.reason = reason
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case command
        case ok
        case result
        case state
        case releaseID = "release_id"
        case engineSerial = "engine_serial"
        case runtimeSerial = "runtime_serial"
        case generation
        case reason
        case error
    }
}

public struct StatusOutput: Codable, Equatable, Sendable {
    public var schema: Int
    public var store: String
    public var state: String
    public var transaction: UpdateTransaction?
    public var stagedGeneration: Int?
    public var stagedReleaseID: String?
    public var installedEngineSerial: UInt64?
    public var installedRuntimeSerial: UInt64?
    public var lastCheckAt: Date?
    public var lastResult: String?
    public var lastError: String?
    public var retryAttempt: Int
    public var nextRetryAt: Date?
    public var channels: [String: ChannelTrustState]

    enum CodingKeys: String, CodingKey {
        case schema
        case store
        case state
        case transaction
        case stagedGeneration = "staged_generation"
        case stagedReleaseID = "staged_release_id"
        case installedEngineSerial = "installed_engine_serial"
        case installedRuntimeSerial = "installed_runtime_serial"
        case lastCheckAt = "last_check_at"
        case lastResult = "last_result"
        case lastError = "last_error"
        case retryAttempt = "retry_attempt"
        case nextRetryAt = "next_retry_at"
        case channels
    }
}

public final class UpdateCoordinator {
    public let layout: StoreLayout
    public var options: UpdaterOptions
    var crashFaultPoint: FaultPoint?
    var availableCapacityOverride: UInt64?

    public init(storeRoot: URL, options: UpdaterOptions = UpdaterOptions()) {
        layout = StoreLayout(root: storeRoot)
        self.options = options
    }

    public func check(manual: Bool) async throws -> CheckOutcome {
        let lock = try UpdateLock(layout: layout)
        defer { _ = lock }
        do {
            return try await performCheck(manual: manual)
        } catch let crash as SimulatedCrash {
            options.logger?.log("simulated_crash", details: ["point": crash.point.rawValue])
            throw crash
        } catch {
            let state = (try? StateStore.loadState(layout: layout)) ?? UpdateState()
            try recordFailure(error: error, state: state)
            options.logger?.log("check_failed", details: ["error": String(describing: error)])
            throw error
        }
    }

    public func status() throws -> StatusOutput {
        let state = try StateStore.loadState(layout: layout)
        let installed = try? activeGenerationMetadata()
        return StatusOutput(
            schema: 1,
            store: layout.root.path,
            state: state.phase.rawValue,
            transaction: state.transaction,
            stagedGeneration: state.stagedGeneration,
            stagedReleaseID: state.stagedReleaseID,
            installedEngineSerial: installed?.engineSerial,
            installedRuntimeSerial: installed?.runtimeSerial,
            lastCheckAt: state.lastCheckAt,
            lastResult: state.lastResult,
            lastError: state.lastError,
            retryAttempt: state.retryAttempt,
            nextRetryAt: state.nextRetryAt,
            channels: state.channels
        )
    }

    private func performCheck(manual: Bool) async throws -> CheckOutcome {
        var state = try StateStore.loadState(layout: layout)
        let metadata = try StateStore.loadMetadata(layout: layout)
        if !manual, let nextRetryAt = state.nextRetryAt, nextRetryAt > options.now() {
            return CheckOutcome(result: "backoff", state: state.phase, generation: state.stagedGeneration, reason: "retry not due")
        }

        if state.phase == .downloading || state.phase == .verifying || state.phase == .checking,
           state.transaction != nil {
            return try await resumeTransaction(state: &state, metadata: metadata)
        }

        state.phase = .checking
        state.transaction = nil
        state.lastCheckAt = options.now()
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("check_started", details: ["kind": manual ? "manual" : "automatic", "channel": options.channel])

        let client = HTTPClient(options: options.http)
        let fetched = try await client.fetchManifest(urls: options.resolvedManifestURLs(), cacheFile: layout.manifestCacheFile)
        let channelState = state.channels[options.channel] ?? ChannelTrustState()
        let verifier = ManifestVerifier(rootKeys: options.rootKeys)
        let verified = try verifier.verify(
            envelopeData: fetched.data,
            context: VerificationContext(
                now: options.now(),
                channel: options.channel,
                highestAcceptedManifestSerial: channelState.highestManifestSerial,
                highestAcceptedDelegationVersion: channelState.highestDelegationVersion
            )
        )
        var newChannelState = channelState
        newChannelState.highestManifestSerial = max(channelState.highestManifestSerial, verified.manifest.serial)
        newChannelState.highestDelegationVersion = max(channelState.highestDelegationVersion, verified.delegation.version)
        newChannelState.lastAcceptedManifestAt = options.now()
        state.channels[options.channel] = newChannelState
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("manifest_accepted", details: [
            "serial": String(verified.manifest.serial),
            "url": fetched.url.host ?? "",
            "etag": fetched.notModified ? "not-modified" : "fresh"
        ])

        let clientContext = try makeClientContext(metadata: metadata, manual: manual)
        switch UpdateEvaluator.evaluate(manifest: verified.manifest, context: clientContext) {
        case .noUpdate(let reason):
            state.phase = .idle
            state.transaction = nil
            state.retryAttempt = 0
            state.nextRetryAt = nil
            state.lastResult = "no_update"
            state.lastError = nil
            try StateStore.saveState(state, layout: layout)
            options.logger?.log("no_update", details: ["reason": String(describing: reason)])
            return CheckOutcome(result: "no_update", state: .idle, reason: String(describing: reason))
        case .rollback(let rollback):
            state.phase = .idle
            state.retryAttempt = 0
            state.nextRetryAt = nil
            state.lastResult = "rollback_available"
            state.lastError = nil
            try StateStore.saveState(state, layout: layout)
            return CheckOutcome(
                result: "rollback_available",
                state: .idle,
                engineSerial: rollback.to.serial,
                reason: "rollback target is already on disk; activation is U5"
            )
        case .update(let candidate):
            return try await beginTransaction(candidate: candidate, envelope: fetched.data, state: &state)
        }
    }

    private func beginTransaction(candidate: UpdateCandidate, envelope: Data, state: inout UpdateState) async throws -> CheckOutcome {
        let generation = try nextGenerationNumber()
        let transactionID = UUID().uuidString.lowercased()
        let transactionDirectory = layout.stagingDirectory.appendingPathComponent(transactionID, isDirectory: true)
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let envelopeFile = transactionDirectory.appendingPathComponent("manifest-envelope.json")
        try AtomicFileWriter.write(envelope, to: envelopeFile, mode: 0o600)

        var assets: [TransactionAsset] = []
        var requiredSpace: UInt64 = 500 * 1024 * 1024
        if !FileManager.default.fileExists(atPath: layout.engineDirectory(serial: candidate.engine.serial).path) {
            let pin = AssetPin(asset: candidate.engine.asset)
            requiredSpace += pin.size + pin.unpackedSize
            assets.append(TransactionAsset(
                kind: .engine,
                serial: candidate.engine.serial,
                pin: pin,
                partFile: transactionDirectory.appendingPathComponent("engine-\(candidate.engine.serial).zip.part").path,
                extractDirectory: transactionDirectory.appendingPathComponent("extracted-engine-\(candidate.engine.serial)", isDirectory: true).path
            ))
        }
        if !FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: candidate.runtime.serial).path) {
            let pin = AssetPin(asset: candidate.runtime.asset)
            requiredSpace += pin.size + pin.unpackedSize
            assets.append(TransactionAsset(
                kind: .runtime,
                serial: candidate.runtime.serial,
                pin: pin,
                partFile: transactionDirectory.appendingPathComponent("runtime-\(candidate.runtime.serial).zip.part").path,
                extractDirectory: transactionDirectory.appendingPathComponent("extracted-runtime-\(candidate.runtime.serial)", isDirectory: true).path
            ))
        }
        let available = availableCapacityOverride ?? FileUtilities.volumeAvailableCapacity(at: layout.root)
        guard available >= requiredSpace else {
            throw UpdaterError.notEnoughDiskSpace(required: requiredSpace, available: available)
        }

        let now = options.now()
        let transaction = UpdateTransaction(
            id: transactionID,
            releaseID: candidate.release.id,
            manifestSerial: 0,
            targetEngineSerial: candidate.engine.serial,
            targetRuntimeSerial: candidate.runtime.serial,
            generation: generation,
            manifestEnvelopeFile: envelopeFile.path,
            assets: assets,
            createdAt: now,
            updatedAt: now
        )
        var mutableTransaction = transaction
        let verified = try loadVerifiedManifest(envelopeFile: envelopeFile)
        mutableTransaction.manifestSerial = verified.manifest.serial
        state.transaction = mutableTransaction
        state.phase = mutableTransaction.assets.isEmpty ? .verifying : .downloading
        try saveTransactionState(state: &state, transaction: &mutableTransaction)
        options.logger?.log("transaction_started", transaction: transactionID, details: [
            "release": candidate.release.id,
            "engine": String(candidate.engine.serial),
            "runtime": String(candidate.runtime.serial)
        ])
        return try await processTransaction(state: &state, transaction: &mutableTransaction)
    }

    private func resumeTransaction(state: inout UpdateState, metadata: StoreMetadata) async throws -> CheckOutcome {
        guard var transaction = state.transaction else {
            state.phase = .idle
            try StateStore.saveState(state, layout: layout)
            return CheckOutcome(result: "recovered_empty_transaction", state: .idle)
        }
        options.logger?.log("transaction_resumed", transaction: transaction.id, details: ["phase": state.phase.rawValue])
        return try await processTransaction(state: &state, transaction: &transaction)
    }

    private func processTransaction(state: inout UpdateState, transaction: inout UpdateTransaction) async throws -> CheckOutcome {
        let client = HTTPClient(options: options.http)
        for index in transaction.assets.indices {
            var asset = transaction.assets[index]
            let finalDirectory = asset.kind == .engine ? layout.engineDirectory(serial: asset.serial) : layout.runtimeDirectory(serial: asset.serial)
            if FileManager.default.fileExists(atPath: finalDirectory.path) {
                asset.installedInStore = true
                asset.downloadComplete = true
                asset.extractionComplete = true
                asset.verificationComplete = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                continue
            }

            if !asset.downloadComplete {
                state.phase = .downloading
                try saveTransactionState(state: &state, transaction: &transaction)
                let partFile = URL(fileURLWithPath: asset.partFile)
                do {
                    try await client.downloadAsset(pin: asset.pin, partFile: partFile)
                } catch {
                    if isDownloadInterruption(error) {
                        throw DownloadInterruption(underlying: error)
                    }
                    throw error
                }
                let actualSize = try FileUtilities.fileSize(at: partFile)
                guard actualSize == asset.pin.size else {
                    throw UpdaterError.downloadSizeMismatch(expected: asset.pin.size, actual: actualSize)
                }
                let hash = try FileUtilities.sha256File(at: partFile)
                guard hash == asset.pin.sha256 else {
                    throw UpdaterError.sha256Mismatch(path: partFile.path)
                }
                asset.bytesDownloaded = actualSize
                asset.downloadComplete = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                try injectFault(.afterDownload)
            }

            if !asset.extractionComplete {
                state.phase = .verifying
                try saveTransactionState(state: &state, transaction: &transaction)
                let extractDirectory = URL(fileURLWithPath: asset.extractDirectory, isDirectory: true)
                try FileUtilities.removeItemIfExists(at: extractDirectory)
                try FileManager.default.createDirectory(at: extractDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                _ = try ProcessRunner.requireSuccess(
                    URL(fileURLWithPath: "/usr/bin/ditto"),
                    arguments: ["-x", "-k", asset.partFile, asset.extractDirectory]
                )
                asset.extractionComplete = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                try injectFault(.afterExtraction)
            }

            if !asset.verificationComplete {
                state.phase = .verifying
                try saveTransactionState(state: &state, transaction: &transaction)
                let extractDirectory = URL(fileURLWithPath: asset.extractDirectory, isDirectory: true)
                switch asset.kind {
                case .engine:
                    _ = try ArtifactVerifier.verifyExtractedEngine(root: extractDirectory, pin: asset.pin, tools: options.verificationTools)
                case .runtime:
                    if options.verificationTools.verifyCodeSignatures {
                        try ArtifactVerifier.verifyExtractedRuntime(root: extractDirectory, pin: asset.pin)
                    } else {
                        try ArtifactVerifier.verifyTree(root: extractDirectory, pin: asset.pin, kind: .runtime, serial: asset.serial)
                    }
                }
                asset.verificationComplete = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
            }

            if !asset.installedInStore {
                try FileManager.default.createDirectory(at: finalDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
                let extractDirectory = URL(fileURLWithPath: asset.extractDirectory, isDirectory: true)
                if !FileManager.default.fileExists(atPath: finalDirectory.path) {
                    try FileManager.default.moveItem(at: extractDirectory, to: finalDirectory)
                }
                asset.installedInStore = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
            }
        }

        try await stageGeneration(state: &state, transaction: &transaction)
        return CheckOutcome(
            result: "update_staged",
            state: .staged,
            releaseID: transaction.releaseID,
            engineSerial: transaction.targetEngineSerial,
            runtimeSerial: transaction.targetRuntimeSerial,
            generation: transaction.generation
        )
    }

    private func stageGeneration(state: inout UpdateState, transaction: inout UpdateTransaction) async throws {
        state.phase = .verifying
        try saveTransactionState(state: &state, transaction: &transaction)
        let verified = try loadVerifiedManifest(envelopeFile: URL(fileURLWithPath: transaction.manifestEnvelopeFile))
        guard let engine = verified.manifest.engine(serial: transaction.targetEngineSerial),
              let runtime = verified.manifest.runtime(serial: transaction.targetRuntimeSerial) else {
            throw UpdaterError.verificationFailed("staged manifest no longer describes the target generation")
        }
        let transactionDirectory = URL(fileURLWithPath: transaction.manifestEnvelopeFile).deletingLastPathComponent()
        let stagingGeneration = transactionDirectory.appendingPathComponent("Generation", isDirectory: true)
        let finalGeneration = layout.generationDirectory(transaction.generation)
        if !FileManager.default.fileExists(atPath: finalGeneration.path) {
            try FileUtilities.removeItemIfExists(at: stagingGeneration)
            try FileManager.default.createDirectory(at: stagingGeneration, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileUtilities.replaceSymlink(
                at: stagingGeneration.appendingPathComponent("ArcCore.framework"),
                target: "../../Engines.noindex/\(engine.serial)/ArcCore.framework"
            )
            try FileUtilities.replaceSymlink(
                at: stagingGeneration.appendingPathComponent("Runtime"),
                target: "../../Runtimes/\(runtime.serial)"
            )
            try StateStore.saveGenerationMetadata(
                GenerationMetadata(
                    engineSerial: engine.serial,
                    engineName: engine.name,
                    engineChromium: engine.chromium,
                    runtimeSerial: runtime.serial,
                    runtimeVersion: runtime.version,
                    createdAt: options.now()
                ),
                at: stagingGeneration.appendingPathComponent("generation.json")
            )
            try injectFault(.beforeGenerationRename)
            try FileManager.default.createDirectory(at: layout.generationsDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: stagingGeneration, to: finalGeneration)
        }
        try injectFault(.afterGenerationRename)

        if let oldGeneration = state.stagedGeneration, oldGeneration != transaction.generation {
            let active = try? FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path)
            if active != "Generations/\(oldGeneration)" {
                try? FileManager.default.removeItem(at: layout.generationDirectory(oldGeneration))
            }
        }

        state.phase = .staged
        state.transaction = nil
        state.stagedGeneration = transaction.generation
        state.stagedReleaseID = transaction.releaseID
        state.retryAttempt = 0
        state.nextRetryAt = nil
        state.lastResult = "update_staged"
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("update_staged", transaction: transaction.id, details: [
            "release": transaction.releaseID,
            "generation": String(transaction.generation),
            "engine": String(transaction.targetEngineSerial),
            "runtime": String(transaction.targetRuntimeSerial)
        ])
        try? FileManager.default.removeItem(at: transactionDirectory)
    }

    private func recordFailure(error: Error, state input: UpdateState) throws {
        var state = input
        state.lastCheckAt = options.now()
        state.lastError = String(describing: error)
        state.lastResult = "error"
        let delay = options.backoffDelays[min(state.retryAttempt, max(0, options.backoffDelays.count - 1))]
        state.retryAttempt += 1
        state.nextRetryAt = options.now().addingTimeInterval(delay)

        if let interruption = error as? DownloadInterruption, state.transaction != nil {
            state.phase = .downloading
            state.lastError = String(describing: interruption.underlying)
        } else {
            if let transaction = state.transaction {
                let transactionDirectory = URL(fileURLWithPath: transaction.manifestEnvelopeFile).deletingLastPathComponent()
                try? FileManager.default.removeItem(at: transactionDirectory)
            }
            state.transaction = nil
            state.phase = .idle
        }
        try StateStore.saveState(state, layout: layout)
    }

    private func saveTransactionState(state: inout UpdateState, transaction: inout UpdateTransaction) throws {
        transaction.updatedAt = options.now()
        state.transaction = transaction
        try StateStore.saveState(state, layout: layout)
    }

    private func makeClientContext(metadata: StoreMetadata, manual: Bool) throws -> ClientContext {
        let active = try? activeGenerationMetadata()
        let macVersion = ProcessInfo.processInfo.operatingSystemVersion
        let macOS = "\(macVersion.majorVersion).\(macVersion.minorVersion).\(macVersion.patchVersion)"
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return ClientContext(
            channel: options.channel,
            installID: metadata.installID,
            checkKind: manual ? .manual : .automatic,
            installedEngineSerial: active?.engineSerial ?? 0,
            installedEngineChromium: active?.engineChromium ?? "0.0.0.0",
            installedRuntimeSerial: active?.runtimeSerial ?? 0,
            shellFormat: metadata.shellFormat,
            arcBuild: metadata.arcBuild,
            architecture: architecture,
            macOSVersion: macOS,
            onDiskEngineSerials: onDiskEngineSerials()
        )
    }

    private func activeGenerationMetadata() throws -> GenerationMetadata? {
        guard FileManager.default.fileExists(atPath: layout.activeLink.path) else { return nil }
        let active = layout.activeLink.resolvingSymlinksInPath()
        let file = active.appendingPathComponent("generation.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try StateStore.loadGenerationMetadata(at: file)
    }

    private func onDiskEngineSerials() -> Set<UInt64> {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.enginesDirectory.path) else { return [] }
        return Set(names.compactMap(UInt64.init))
    }

    private func nextGenerationNumber() throws -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path)) ?? []
        let numbers = names.compactMap(Int.init)
        return (numbers.max() ?? 0) + 1
    }

    private func loadVerifiedManifest(envelopeFile: URL) throws -> VerifiedManifest {
        let data = try Data(contentsOf: envelopeFile)
        return try ManifestVerifier(rootKeys: options.rootKeys).verify(
            envelopeData: data,
            context: VerificationContext(now: options.now(), channel: options.channel)
        )
    }

    private func injectFault(_ point: FaultPoint) throws {
        if crashFaultPoint == point {
            throw SimulatedCrash(point: point)
        }
    }

    private func isDownloadInterruption(_ error: Error) -> Bool {
        if error is DownloadInterruption { return true }
        if let updaterError = error as? UpdaterError {
            switch updaterError {
            case .manifestUnavailable:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }
}

struct DownloadInterruption: Error {
    let underlying: Error
}
