import Foundation
import ArcAliveUpdateCore

public struct UpdaterOptions {
    public var channel: String
    public var manifestURLs: [String]?
    public var rootKeys: [Ed25519PublicKey]
    public var http: HTTPClientOptions
    public var verificationTools: VerificationTools
    public var backoffDelays: [TimeInterval]
    public var automaticMinimumInterval: TimeInterval
    public var logger: UpdateLogger?
    public var now: () -> Date
    public var isCancelled: @Sendable () -> Bool

    public init(
        channel: String = "stable",
        manifestURLs: [String]? = nil,
        rootKeys: [Ed25519PublicKey] = TrustAnchors.production,
        http: HTTPClientOptions = HTTPClientOptions(),
        verificationTools: VerificationTools = VerificationTools(),
        backoffDelays: [TimeInterval] = [3_600, 21_600, 86_400],
        automaticMinimumInterval: TimeInterval = 3_600,
        logger: UpdateLogger? = nil,
        now: @escaping () -> Date = Date.init,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) {
        self.channel = channel
        self.manifestURLs = manifestURLs
        self.rootKeys = rootKeys
        self.http = http
        self.verificationTools = verificationTools
        self.backoffDelays = backoffDelays
        self.automaticMinimumInterval = automaticMinimumInterval
        self.logger = logger
        self.now = now
        self.isCancelled = isCancelled
    }

    public func resolvedManifestURLs() -> [String] {
        if let manifestURLs, !manifestURLs.isEmpty { return manifestURLs }
        return [
            "https://arc.axu.dev/update/v1/\(channel).json",
            "https://raw.githubusercontent.com/AdamEXu/arc-keepalive/pages/update/v1/\(channel).json"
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
    public var availableUpdate: AvailableUpdate?
    public var installedEngineSerial: UInt64?
    public var installedRuntimeSerial: UInt64?
    public var lastCheckAt: Date?
    public var lastNetworkCheckAt: Date?
    public var lastResult: String?
    public var lastReason: String?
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
        case availableUpdate = "available"
        case installedEngineSerial = "installed_engine_serial"
        case installedRuntimeSerial = "installed_runtime_serial"
        case lastCheckAt = "last_check_at"
        case lastNetworkCheckAt = "last_network_check_at"
        case lastResult = "last_result"
        case lastReason = "last_reason"
        case lastError = "last_error"
        case retryAttempt = "retry_attempt"
        case nextRetryAt = "next_retry_at"
        case channels
    }
}

public final class UpdateCoordinator {
    public let layout: StoreLayout
    public var options: UpdaterOptions
    public var eventEmitter: UpdateEventEmitter?
    var crashFaultPoint: FaultPoint?
    var availableCapacityOverride: UInt64?

    public init(storeRoot: URL, options: UpdaterOptions = UpdaterOptions()) {
        layout = StoreLayout(root: storeRoot)
        self.options = options
    }

    public func check(manual: Bool) async throws -> CheckOutcome {
        try await check(manual: manual, noStage: false)
    }

    public func check(manual: Bool, noStage: Bool) async throws -> CheckOutcome {
        eventEmitter?.emit("checking")
        do {
            let lock = try UpdateLock(layout: layout)
            defer { _ = lock }
            let outcome = try await performCheck(manual: manual, noStage: noStage)
            emitTerminalResult(for: outcome)
            return outcome
        } catch UpdaterError.cancelled {
            var state = (try? StateStore.loadState(layout: layout)) ?? UpdateState()
            try recordCancellation(state: &state)
            let outcome = CheckOutcome(result: "cancelled", state: state.phase, generation: state.stagedGeneration, reason: "cancelled", error: "cancelled", ok: false)
            emitTerminalResult(for: outcome)
            return outcome
        } catch let crash as SimulatedCrash {
            options.logger?.log("simulated_crash", details: ["point": crash.point.rawValue])
            throw crash
        } catch {
            let state = (try? StateStore.loadState(layout: layout)) ?? UpdateState()
            try recordFailure(error: error, state: state)
            options.logger?.log("check_failed", details: ["error": String(describing: error)])
            emitErrorResult(error)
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
            availableUpdate: state.availableUpdate,
            installedEngineSerial: installed?.engineSerial,
            installedRuntimeSerial: installed?.runtimeSerial,
            lastCheckAt: state.lastCheckAt,
            lastNetworkCheckAt: state.lastNetworkCheckAt,
            lastResult: state.lastResult,
            lastReason: state.lastReason,
            lastError: state.lastError,
            retryAttempt: state.retryAttempt,
            nextRetryAt: state.nextRetryAt,
            channels: state.channels
        )
    }

    private func performCheck(manual: Bool, noStage: Bool) async throws -> CheckOutcome {
        var state = try StateStore.loadState(layout: layout)
        let metadata = try StateStore.loadMetadata(layout: layout)
        try validateStoreOwnership(metadata: metadata)
        try cleanupStaleStaging(activeTransaction: state.transaction)

        if state.transaction != nil {
            return try await resumeTransaction(state: &state)
        }

        if !manual, let nextRetryAt = state.nextRetryAt, nextRetryAt > options.now() {
            return CheckOutcome(result: "backoff", state: state.phase, generation: state.stagedGeneration, reason: "retry not due")
        }

        if state.phase != .staged {
            state.phase = .checking
        }
        state.transaction = nil
        state.lastCheckAt = options.now()
        state.lastReason = nil
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("check_started", details: ["kind": manual ? "manual" : "automatic", "channel": options.channel])

        let client = HTTPClient(options: options.http)
        let channelState = state.channels[options.channel] ?? ChannelTrustState()
        let verifier = ManifestVerifier(rootKeys: options.rootKeys)
        let urls = manifestURLs(state: state)
        let useCacheOnly = shouldUseManifestCacheOnly(state: state, manual: manual)
        var fetchedCandidate: FetchedData?
        var verifiedCandidate: VerifiedManifest?
        var manifestFailures: [String] = []
        var networkAttemptRecorded = false
        for manifestURL in urls {
            do {
                try throwIfCancelled()
                let candidateFetch: FetchedData
                if useCacheOnly {
                    guard let cached = client.cachedManifest(url: manifestURL, cacheFile: layout.manifestCacheFile, channel: options.channel) else {
                        throw UpdaterError.manifestUnavailable("no cached manifest for \(manifestURL)")
                    }
                    candidateFetch = cached
                } else {
                    if !networkAttemptRecorded {
                        networkAttemptRecorded = true
                        state.lastNetworkCheckAt = options.now()
                        try StateStore.saveState(state, layout: layout)
                    }
                    candidateFetch = try await client.fetchManifest(urls: [manifestURL], cacheFile: layout.manifestCacheFile, channel: options.channel)
                }
                let candidate = try verifier.verify(
                    envelopeData: candidateFetch.data,
                    context: VerificationContext(
                        now: options.now(),
                        channel: options.channel,
                        highestAcceptedManifestSerial: channelState.highestManifestSerial,
                        highestAcceptedDelegationVersion: channelState.highestDelegationVersion
                    )
                )
                client.recordAcceptedManifest(candidateFetch, cacheFile: layout.manifestCacheFile, channel: options.channel)
                fetchedCandidate = candidateFetch
                verifiedCandidate = candidate
                break
            } catch UpdaterError.cancelled {
                throw UpdaterError.cancelled
            } catch {
                manifestFailures.append("\(manifestURL): \(error)")
                options.logger?.log("manifest_rejected", details: ["url": manifestURL, "error": String(describing: error)])
            }
        }
        guard let fetched = fetchedCandidate, let verified = verifiedCandidate else {
            throw UpdaterError.manifestUnavailable(manifestFailures.joined(separator: "; "))
        }
        var newChannelState = channelState
        newChannelState.highestManifestSerial = max(channelState.highestManifestSerial, verified.manifest.serial)
        newChannelState.highestDelegationVersion = max(channelState.highestDelegationVersion, verified.delegation.version)
        newChannelState.lastAcceptedManifestAt = options.now()
        newChannelState.manifestURLs = verified.manifest.manifestURLs
        state.channels[options.channel] = newChannelState
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("manifest_accepted", details: [
            "serial": String(verified.manifest.serial),
            "url": fetched.url.host ?? "",
            "etag": fetched.notModified ? "not-modified" : "fresh",
            "cache_only": useCacheOnly ? "yes" : "no"
        ])

        let clientContext = try makeClientContext(metadata: metadata, manual: manual)
        switch UpdateEvaluator.evaluate(manifest: verified.manifest, context: clientContext) {
        case .noUpdate(let reason):
            if case .held(let heldSerial) = reason {
                discardHeldStagedGeneration(heldSerial: heldSerial, state: &state)
            }
            state.phase = state.stagedGeneration == nil ? .idle : .staged
            state.transaction = nil
            state.availableUpdate = nil
            state.retryAttempt = 0
            state.nextRetryAt = nil
            state.lastResult = "no_update"
            state.lastReason = noUpdateReasonCode(reason)
            state.lastError = nil
            try StateStore.saveState(state, layout: layout)
            let reasonCode = noUpdateReasonCode(reason)
            options.logger?.log("no_update", details: ["reason": reasonCode])
            return CheckOutcome(result: "no_update", state: state.phase, generation: state.stagedGeneration, reason: reasonCode)
        case .rollback(let rollback):
            state.phase = state.stagedGeneration == nil ? .idle : .staged
            state.retryAttempt = 0
            state.nextRetryAt = nil
            state.lastResult = "rollback_available"
            state.lastReason = "rollback_available"
            state.lastError = nil
            try StateStore.saveState(state, layout: layout)
            return CheckOutcome(
                result: "rollback_available",
                state: state.phase,
                engineSerial: rollback.to.serial,
                reason: "rollback target is already on disk; activation is U5"
            )
        case .update(let candidate):
            if state.quarantinedEngineSerials.contains(candidate.engine.serial) {
                state.phase = state.stagedGeneration == nil ? .idle : .staged
                state.transaction = nil
                state.availableUpdate = nil
                state.lastResult = "no_update"
                state.lastReason = "quarantined"
                state.lastError = nil
                try StateStore.saveState(state, layout: layout)
                return CheckOutcome(result: "no_update", state: state.phase, engineSerial: candidate.engine.serial, reason: "quarantined")
            }
            if let stagedGeneration = state.stagedGeneration,
               let staged = try? generationMetadata(number: stagedGeneration),
               staged.engineSerial >= candidate.engine.serial,
               staged.runtimeSerial >= candidate.runtime.serial {
                state.phase = .staged
                state.availableUpdate = nil
                state.lastResult = "already_staged"
                state.lastReason = "already_staged"
                state.lastError = nil
                state.retryAttempt = 0
                state.nextRetryAt = nil
                try StateStore.saveState(state, layout: layout)
                return CheckOutcome(
                    result: "already_staged",
                    state: .staged,
                    releaseID: state.stagedReleaseID,
                    engineSerial: staged.engineSerial,
                    runtimeSerial: staged.runtimeSerial,
                    generation: stagedGeneration
                )
            }
            let display = ReleaseDisplayMetadata(payloadData: verified.payloadData, releaseID: candidate.release.id, engineSerial: candidate.engine.serial)
            let downloadBytes = missingDownloadBytes(candidate: candidate)
            emitUpdateFound(candidate: candidate, display: display, downloadBytes: downloadBytes)
            let available = AvailableUpdate(
                releaseID: candidate.release.id,
                build: display.build,
                title: display.title,
                critical: candidate.release.critical,
                engineName: candidate.engine.name,
                engineChromium: candidate.engine.chromium,
                runtimeVersion: candidate.runtime.version,
                downloadBytes: downloadBytes,
                foundAt: options.now()
            )
            if noStage {
                state.phase = state.stagedGeneration == nil ? .idle : .staged
                state.availableUpdate = available
                state.retryAttempt = 0
                state.nextRetryAt = nil
                state.lastResult = "available"
                state.lastReason = nil
                state.lastError = nil
                try StateStore.saveState(state, layout: layout)
                return CheckOutcome(
                    result: "available",
                    state: state.phase,
                    releaseID: candidate.release.id,
                    engineSerial: candidate.engine.serial,
                    runtimeSerial: candidate.runtime.serial,
                    generation: state.stagedGeneration
                )
            }
            return try await beginTransaction(candidate: candidate, envelope: fetched.data, verified: verified, available: available, state: &state)
        }
    }

    private func beginTransaction(candidate: UpdateCandidate, envelope: Data, verified: VerifiedManifest, available: AvailableUpdate, state: inout UpdateState) async throws -> CheckOutcome {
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
        let availableCapacity = availableCapacityOverride ?? FileUtilities.volumeAvailableCapacity(at: layout.root)
        guard availableCapacity >= requiredSpace else {
            throw UpdaterError.notEnoughDiskSpace(required: requiredSpace, available: availableCapacity)
        }

        let now = options.now()
        var transaction = UpdateTransaction(
            id: transactionID,
            releaseID: candidate.release.id,
            manifestSerial: verified.manifest.serial,
            targetEngineSerial: candidate.engine.serial,
            targetRuntimeSerial: candidate.runtime.serial,
            generation: generation,
            manifestEnvelopeFile: envelopeFile.path,
            assets: assets,
            createdAt: now,
            updatedAt: now
        )
        state.transaction = transaction
        state.availableUpdate = available
        state.phase = transaction.assets.isEmpty ? .verifying : .downloading
        try saveTransactionState(state: &state, transaction: &transaction)
        options.logger?.log("transaction_started", transaction: transactionID, details: [
            "release": candidate.release.id,
            "engine": String(candidate.engine.serial),
            "runtime": String(candidate.runtime.serial)
        ])
        return try await processTransaction(state: &state, transaction: &transaction)
    }

    private func resumeTransaction(state: inout UpdateState) async throws -> CheckOutcome {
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
        let totalBytes = transaction.assets.reduce(UInt64(0)) { $0 + $1.pin.size }
        var initialBytes: [Int: UInt64] = [:]
        for (index, asset) in transaction.assets.enumerated() {
            if asset.downloadComplete {
                initialBytes[index] = asset.pin.size
            } else if let size = try? FileUtilities.fileSize(at: URL(fileURLWithPath: asset.partFile)) {
                initialBytes[index] = min(size, asset.pin.size)
            }
        }
        let progressReporter = DownloadProgressReporter(emitter: eventEmitter, totalBytes: totalBytes, initialBytes: initialBytes)
        eventEmitter?.emit("download_started", fields: [
            "total_bytes": NSNumber(value: totalBytes),
            "resumed_bytes": NSNumber(value: progressReporter.resumedBytes)
        ])

        for index in transaction.assets.indices {
            try throwIfCancelled()
            var asset = transaction.assets[index]
            let finalDirectory = artifactDirectory(kind: asset.kind, serial: asset.serial)
            if markAlreadyInstalledAsset(&asset, finalDirectory: finalDirectory) {
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                continue
            }
            guard !asset.downloadComplete else { continue }
            state.phase = .downloading
            try saveTransactionState(state: &state, transaction: &transaction)
            let partFile = URL(fileURLWithPath: asset.partFile)
            do {
                try await client.downloadAsset(pin: asset.pin, partFile: partFile) { bytes in
                    progressReporter.update(assetIndex: index, bytes: bytes)
                }
            } catch UpdaterError.cancelled {
                throw UpdaterError.cancelled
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
            progressReporter.update(assetIndex: index, bytes: actualSize)
            try saveTransactionState(state: &state, transaction: &transaction)
            try injectFault(.afterDownload)
        }
        eventEmitter?.emit("download_complete")
        eventEmitter?.emit("verify_progress", fields: ["fraction": 0.0])

        let verificationCount = max(1, transaction.assets.count)
        for index in transaction.assets.indices {
            try throwIfCancelled()
            var asset = transaction.assets[index]
            let finalDirectory = artifactDirectory(kind: asset.kind, serial: asset.serial)
            if markAlreadyInstalledAsset(&asset, finalDirectory: finalDirectory) {
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                continue
            }
            let baseFraction = Double(index) / Double(verificationCount)
            let step = 1.0 / Double(verificationCount)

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
                eventEmitter?.emit("verify_progress", fields: ["fraction": baseFraction + step * 0.25])
                try injectFault(.afterExtraction)
            }

            if !asset.verificationComplete {
                state.phase = .verifying
                try saveTransactionState(state: &state, transaction: &transaction)
                let extractDirectory = URL(fileURLWithPath: asset.extractDirectory, isDirectory: true)
                switch asset.kind {
                case .engine:
                    _ = try ArtifactVerifier.verifyExtractedEngine(root: extractDirectory, pin: asset.pin, serial: asset.serial, tools: options.verificationTools)
                case .runtime:
                    if options.verificationTools.verifyCodeSignatures {
                        try ArtifactVerifier.verifyExtractedRuntime(root: extractDirectory, pin: asset.pin, serial: asset.serial)
                    } else {
                        try ArtifactVerifier.verifyTree(root: extractDirectory, pin: asset.pin, kind: .runtime, serial: asset.serial)
                    }
                }
                asset.verificationComplete = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                eventEmitter?.emit("verify_progress", fields: ["fraction": baseFraction + step * 0.75])
            }

            if !asset.installedInStore {
                try FileManager.default.createDirectory(at: finalDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
                let extractDirectory = URL(fileURLWithPath: asset.extractDirectory, isDirectory: true)
                let installSource = try preparedInstallSource(asset: asset, extractDirectory: extractDirectory)
                if !FileManager.default.fileExists(atPath: finalDirectory.path) {
                    try FileManager.default.moveItem(at: installSource, to: finalDirectory)
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: finalDirectory.path)
                }
                asset.installedInStore = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                eventEmitter?.emit("verify_progress", fields: ["fraction": baseFraction + step])
            }
        }

        eventEmitter?.emit("verify_progress", fields: ["fraction": 1.0])
        try await stageGeneration(state: &state, transaction: &transaction)
        return CheckOutcome(
            result: "staged",
            state: .staged,
            releaseID: transaction.releaseID,
            engineSerial: transaction.targetEngineSerial,
            runtimeSerial: transaction.targetRuntimeSerial,
            generation: transaction.generation
        )
    }

    private func markAlreadyInstalledAsset(_ asset: inout TransactionAsset, finalDirectory: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: finalDirectory.path) else { return false }
        asset.installedInStore = true
        asset.downloadComplete = true
        asset.extractionComplete = true
        asset.verificationComplete = true
        return true
    }

    private func artifactDirectory(kind: ArtifactKind, serial: UInt64) -> URL {
        kind == .engine ? layout.engineDirectory(serial: serial) : layout.runtimeDirectory(serial: serial)
    }

    private func preparedInstallSource(asset: TransactionAsset, extractDirectory: URL) throws -> URL {
        guard asset.kind == .engine else { return extractDirectory }
        let rootBinary = extractDirectory.appendingPathComponent("Versions/A/ArcCore")
        guard FileManager.default.fileExists(atPath: rootBinary.path) else {
            return extractDirectory
        }
        let wrapper = extractDirectory.deletingLastPathComponent().appendingPathComponent("install-engine-\(asset.serial)", isDirectory: true)
        let wrappedFramework = wrapper.appendingPathComponent("ArcCore.framework", isDirectory: true)
        if FileManager.default.fileExists(atPath: wrappedFramework.appendingPathComponent("Versions/A/ArcCore").path) {
            return wrapper
        }
        try FileUtilities.removeItemIfExists(at: wrapper)
        try FileManager.default.createDirectory(at: wrapper, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.moveItem(at: extractDirectory, to: wrappedFramework)
        return wrapper
    }

    private func stageGeneration(state: inout UpdateState, transaction: inout UpdateTransaction) async throws {
        state.phase = .verifying
        try saveTransactionState(state: &state, transaction: &transaction)
        let verified = try loadVerifiedManifest(envelopeFile: URL(fileURLWithPath: transaction.manifestEnvelopeFile))
        guard let engine = verified.manifest.engine(serial: transaction.targetEngineSerial),
              let runtime = verified.manifest.runtime(serial: transaction.targetRuntimeSerial) else {
            throw UpdaterError.verificationFailed("staged manifest no longer describes the target generation")
        }
        let display = ReleaseDisplayMetadata(payloadData: verified.payloadData, releaseID: verified.manifest.release.id, engineSerial: engine.serial)
        try writeArtifactMetadataIfMissing(engine: engine, runtime: runtime)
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
                    releaseID: verified.manifest.release.id,
                    releaseBuild: display.build,
                    releaseTitle: display.title,
                    critical: verified.manifest.release.critical,
                    createdAt: options.now()
                ),
                at: stagingGeneration.appendingPathComponent("generation.json")
            )
            try AtomicFileWriter.write(Data((display.notesHTML ?? "").utf8), to: stagingGeneration.appendingPathComponent("release-notes.html"))
            try injectFault(.beforeGenerationRename)
            try FileManager.default.createDirectory(at: layout.generationsDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: stagingGeneration, to: finalGeneration)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: finalGeneration.path)
        }
        try injectFault(.afterGenerationRename)

        if let oldGeneration = state.stagedGeneration, oldGeneration != transaction.generation,
           !generationIsActive(oldGeneration) {
            try? FileManager.default.removeItem(at: layout.generationDirectory(oldGeneration))
        }

        state.phase = .staged
        state.transaction = nil
        state.stagedGeneration = transaction.generation
        state.stagedReleaseID = transaction.releaseID
        state.availableUpdate = nil
        state.retryAttempt = 0
        state.nextRetryAt = nil
        state.lastResult = "staged"
        state.lastReason = nil
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        eventEmitter?.emit("staged", fields: ["generation": transaction.generation])
        options.logger?.log("update_staged", transaction: transaction.id, details: [
            "release": transaction.releaseID,
            "generation": String(transaction.generation),
            "engine": String(transaction.targetEngineSerial),
            "runtime": String(transaction.targetRuntimeSerial)
        ])
        try? FileManager.default.removeItem(at: transactionDirectory)
    }

    private func manifestURLs(state: UpdateState) -> [String] {
        if let override = options.manifestURLs, !override.isEmpty { return override }
        if let stored = state.channels[options.channel]?.manifestURLs, !stored.isEmpty { return stored }
        return options.resolvedManifestURLs()
    }

    private func shouldUseManifestCacheOnly(state: UpdateState, manual: Bool) -> Bool {
        guard !manual, options.automaticMinimumInterval > 0,
              let lastNetworkCheckAt = state.lastNetworkCheckAt else { return false }
        return options.now().timeIntervalSince(lastNetworkCheckAt) < options.automaticMinimumInterval
    }

    private func missingDownloadBytes(candidate: UpdateCandidate) -> UInt64 {
        var bytes: UInt64 = 0
        if !FileManager.default.fileExists(atPath: layout.engineDirectory(serial: candidate.engine.serial).path) {
            bytes += candidate.engine.asset.size
        }
        if !FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: candidate.runtime.serial).path) {
            bytes += candidate.runtime.asset.size
        }
        return bytes
    }

    private func emitUpdateFound(candidate: UpdateCandidate, display: ReleaseDisplayMetadata, downloadBytes: UInt64) {
        var release: [String: Any] = [
            "id": candidate.release.id,
            "build": NSNumber(value: display.build),
            "title": display.title,
            "critical": candidate.release.critical,
            "notes_url": display.notesURL
        ]
        if let notesHTML = display.notesHTML {
            release["notes_html"] = notesHTML
        }
        let engineIsMissing = !FileManager.default.fileExists(atPath: layout.engineDirectory(serial: candidate.engine.serial).path)
        let runtimeIsMissing = !FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: candidate.runtime.serial).path)
        let firstAssetURL = engineIsMissing
            ? (candidate.engine.asset.urls.first ?? "")
            : runtimeIsMissing ? (candidate.runtime.asset.urls.first ?? "") : (candidate.engine.asset.urls.first ?? candidate.runtime.asset.urls.first ?? "")
        eventEmitter?.emit("update_found", fields: [
            "release": release,
            "engine": [
                "serial": NSNumber(value: candidate.engine.serial),
                "name": candidate.engine.name,
                "chromium": candidate.engine.chromium,
                "min_macos": candidate.engine.minimumMacOS
            ],
            "runtime": [
                "serial": NSNumber(value: candidate.runtime.serial),
                "version": candidate.runtime.version
            ],
            "download_bytes": NSNumber(value: downloadBytes),
            "first_asset_url": firstAssetURL
        ])
    }

    private func emitTerminalResult(for outcome: CheckOutcome) {
        let eventOutcome: String
        switch outcome.result {
        case "staged", "already_staged": eventOutcome = "staged"
        case "available", "update_available", "rollback_available": eventOutcome = "available"
        case "cancelled": eventOutcome = "cancelled"
        case "no_update", "backoff", "recovered_empty_transaction": eventOutcome = "no_update"
        default: eventOutcome = outcome.ok ? outcome.result : "error"
        }
        var fields: [String: Any] = ["outcome": eventOutcome]
        if let reason = outcome.reason { fields["reason"] = reason }
        fields["message"] = outcome.error ?? outcome.reason ?? outcome.result
        eventEmitter?.emit("result", fields: fields)
    }

    private func emitErrorResult(_ error: Error) {
        eventEmitter?.emit("result", fields: [
            "outcome": "error",
            "reason": errorReason(error),
            "message": String(describing: error)
        ])
    }

    private func errorReason(_ error: Error) -> String {
        let effectiveError = (error as? DownloadInterruption)?.underlying ?? error
        guard let updaterError = effectiveError as? UpdaterError else { return "download_failed" }
        switch updaterError {
        case .lockBusy: return "busy"
        case .invalidStore, .storeNotInitialized: return "not_owner"
        case .notEnoughDiskSpace: return "low_disk_space"
        case .manifestUnavailable(let detail):
            if detail.contains("manifest expired") { return "manifest_expired" }
            let lowercased = detail.lowercased()
            if lowercased.contains("offline") || lowercased.contains("not connected") || lowercased.contains("could not connect") || lowercased.contains("cannot connect") {
                return "offline"
            }
            return "manifest_invalid"
        case .downloadSizeMismatch, .httpStatus, .unexpectedHTTPResponse: return "download_failed"
        case .sha256Mismatch, .treeHashMismatch, .unpackedSizeExceeded, .processFailed, .verificationFailed, .unsupportedAssetFormat: return "verification_failed"
        case .cancelled: return "cancelled"
        case .insecureURL, .forbiddenHost, .invalidURL: return "offline"
        case .corruptState, .missingFile, .commandUnavailable: return "error"
        }
    }

    private func noUpdateReasonCode(_ reason: NoUpdateReason) -> String {
        switch reason {
        case .alreadyCurrent, .channelMismatch: return "already_current"
        case .held: return "held"
        case .outsideRollout: return "outside_rollout"
        case .unsupportedArchitecture: return "architecture"
        case .macOSVersionTooOld: return "macos_too_old"
        case .unsupportedShellFormat: return "shell_format"
        case .unsupportedArcBuild: return "unsupported_arc_build"
        case .engineDowngrade, .chromiumDowngrade, .runtimeDowngrade, .runtimeRequirementNotMet, .unparseableInstalledVersion: return "already_current"
        }
    }

    private func validateStoreOwnership(metadata: StoreMetadata) throws {
        let uid = getuid()
        guard metadata.ownerUID == uid else {
            throw UpdaterError.invalidStore("store is owned by uid \(metadata.ownerUID), current uid is \(uid)")
        }
        var status = stat()
        guard lstat(layout.root.path, &status) == 0 else {
            throw UpdaterError.storeNotInitialized(layout.root.path)
        }
        guard status.st_uid == uid else {
            throw UpdaterError.invalidStore("store directory is owned by uid \(status.st_uid), current uid is \(uid)")
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw UpdaterError.invalidStore("store root is not a directory")
        }
    }

    private func cleanupStaleStaging(activeTransaction: UpdateTransaction?) throws {
        let activeID = activeTransaction.map { URL(fileURLWithPath: $0.manifestEnvelopeFile).deletingLastPathComponent().lastPathComponent }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.stagingDirectory.path)) ?? []
        for name in names where name != "update.lock" && name != activeID {
            try? FileManager.default.removeItem(at: layout.stagingDirectory.appendingPathComponent(name))
        }
    }

    private func generationMetadata(number: Int) throws -> GenerationMetadata {
        try StateStore.loadGenerationMetadata(at: layout.generationDirectory(number).appendingPathComponent("generation.json"))
    }

    private func generationIsActive(_ number: Int) -> Bool {
        guard FileManager.default.fileExists(atPath: layout.activeLink.path) else { return false }
        let active = layout.activeLink.resolvingSymlinksInPath().standardizedFileURL.path
        return active == layout.generationDirectory(number).standardizedFileURL.path
    }

    private func discardHeldStagedGeneration(heldSerial: UInt64, state: inout UpdateState) {
        guard let number = state.stagedGeneration,
              let metadata = try? generationMetadata(number: number),
              metadata.engineSerial == heldSerial || metadata.runtimeSerial == heldSerial else { return }
        if !generationIsActive(number) {
            try? FileManager.default.removeItem(at: layout.generationDirectory(number))
        }
        state.stagedGeneration = nil
        state.stagedReleaseID = nil
        if metadata.engineSerial == heldSerial {
            discardArtifactIfUnreferenced(kind: .engine, serial: heldSerial)
        }
        if metadata.runtimeSerial == heldSerial {
            discardArtifactIfUnreferenced(kind: .runtime, serial: heldSerial)
        }
        options.logger?.log("held_staged_generation_discarded", details: ["generation": String(number), "serial": String(heldSerial)])
    }

    private func discardArtifactIfUnreferenced(kind: ArtifactKind, serial: UInt64) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path)) ?? []
        for name in names {
            guard let number = Int(name),
                  let metadata = try? generationMetadata(number: number) else { continue }
            if kind == .engine, metadata.engineSerial == serial { return }
            if kind == .runtime, metadata.runtimeSerial == serial { return }
        }
        try? FileManager.default.removeItem(at: artifactDirectory(kind: kind, serial: serial))
    }

    private func writeArtifactMetadataIfMissing(engine: EngineDescriptor, runtime: RuntimeDescriptor) throws {
        let engineFile = layout.engineDirectory(serial: engine.serial).appendingPathComponent("engine.json")
        if !FileManager.default.fileExists(atPath: engineFile.path) {
            let object: [String: Any] = [
                "serial": engine.serial,
                "name": engine.name,
                "chromium": engine.chromium,
                "arch": engine.architectures,
                "min_macos": engine.minimumMacOS,
                "same_profile_as": engine.sameProfileAs
            ]
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try AtomicFileWriter.write(data, to: engineFile)
        }
        let runtimeFile = layout.runtimeDirectory(serial: runtime.serial).appendingPathComponent("runtime.json")
        if !FileManager.default.fileExists(atPath: runtimeFile.path) {
            let object: [String: Any] = [
                "serial": runtime.serial,
                "version": runtime.version
            ]
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try AtomicFileWriter.write(data, to: runtimeFile)
        }
    }

    private func recordCancellation(state: inout UpdateState) throws {
        state.lastCheckAt = options.now()
        state.lastResult = "cancelled"
        state.lastReason = "cancelled"
        state.lastError = nil
        state.phase = .idle
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("check_cancelled", details: [:])
    }

    private func recordFailure(error: Error, state input: UpdateState) throws {
        var state = input
        state.lastCheckAt = options.now()
        state.lastError = String(describing: error)
        state.lastResult = "error"
        state.lastReason = errorReason(error)
        let delay: TimeInterval
        if options.backoffDelays.isEmpty {
            delay = 0
        } else {
            delay = options.backoffDelays[min(state.retryAttempt, options.backoffDelays.count - 1)]
        }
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

    private func throwIfCancelled() throws {
        if options.isCancelled() {
            throw UpdaterError.cancelled
        }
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
