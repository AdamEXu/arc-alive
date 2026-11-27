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
        return UpdateEndpoints.compiledInManifestURLs(channel: channel)
    }

    static func appendingCompiledInManifestURLs(to urls: [String], channel: String) -> [String] {
        var result: [String] = []
        for url in urls + UpdateEndpoints.compiledInManifestURLs(channel: channel) where !result.contains(url) {
            result.append(url)
        }
        return result
    }
}

public enum FaultPoint: String, Equatable, Sendable {
    case afterDownload
    case afterExtraction
    case beforeGenerationRename
    case afterGenerationRename
    case beforeActivationRename
    case afterActivationRename
    case afterBackupCopy
    case beforeRollbackRename
    case afterRollbackRename
    case afterProfileMovedAside
    case beforeCommitState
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
        let metadata: StoreMetadata
        do {
            metadata = try validatedStoreMetadata()
        } catch {
            options.logger?.log("check_refused", details: ["error": String(describing: error)])
            emitErrorResult(error)
            throw error
        }
        do {
            let lock = try UpdateLock(layout: layout)
            defer { _ = lock }
            let outcome = try await performCheck(manual: manual, noStage: noStage, metadata: metadata)
            emitTerminalResult(for: outcome)
            return outcome
        } catch UpdaterError.cancelled {
            var state = try StateStore.loadState(layout: layout)
            try recordCancellation(state: &state)
            let outcome = CheckOutcome(result: "cancelled", state: state.phase, generation: state.stagedGeneration, reason: "cancelled", error: "cancelled", ok: false)
            emitTerminalResult(for: outcome)
            return outcome
        } catch UpdaterError.lockBusy {
            emitErrorResult(UpdaterError.lockBusy)
            throw UpdaterError.lockBusy
        } catch let crash as SimulatedCrash {
            options.logger?.log("simulated_crash", details: ["point": crash.point.rawValue])
            throw crash
        } catch {
            if let state = try? StateStore.loadState(layout: layout) {
                try? recordFailure(error: error, state: state)
            }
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
            lastError: state.lastError,
            retryAttempt: state.retryAttempt,
            nextRetryAt: state.nextRetryAt,
            channels: state.channels
        )
    }

    private func performCheck(manual: Bool, noStage: Bool, metadata: StoreMetadata) async throws -> CheckOutcome {
        var state = try StateStore.loadState(layout: layout)
        if state.phase == .activating || state.phase == .probation || state.phase == .rollingBack {
            return CheckOutcome(result: "busy", state: state.phase, generation: state.stagedGeneration, reason: "busy", error: "update lifecycle is \(state.phase.rawValue)", ok: false)
        }
        if let transaction = state.transaction, !transactionIsInsideStaging(transaction) {
            options.logger?.log("transaction_dropped", transaction: transaction.id, details: ["reason": "paths outside staging"])
            state.transaction = nil
            state.phase = state.stagedGeneration == nil ? .idle : .staged
            try StateStore.saveState(state, layout: layout)
        }
        try cleanupStaleStaging(activeTransaction: state.transaction)

        if let transaction = state.transaction, transaction.assets.allSatisfy(\.installedInStore) {
            return try await runTransaction(state: &state) { state in
                try await self.resumeTransaction(state: &state)
            }
        }

        if !manual, let nextRetryAt = state.nextRetryAt, nextRetryAt > options.now() {
            return CheckOutcome(result: "backoff", state: state.phase, generation: state.stagedGeneration)
        }

        if state.phase != .staged, state.transaction == nil {
            state.phase = .checking
        }
        state.lastCheckAt = options.now()
        state.lastError = nil
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("check_started", details: ["kind": manual ? "manual" : "automatic", "channel": options.channel])

        let client = HTTPClient(options: options.http)
        let channelState = state.channels[options.channel] ?? ChannelTrustState()
        let verifier = ManifestVerifier(rootKeys: options.rootKeys)
        let urls = manifestURLs(state: state)
        let passes = shouldUseManifestCacheOnly(state: state, manual: manual) ? [true, false] : [false]
        var useCacheOnly = false
        var fetchedCandidate: FetchedData?
        var verifiedCandidate: VerifiedManifest?
        var manifestFailures: [String] = []
        var manifestErrors: [Error] = []
        var networkAttemptRecorded = false
        manifestPasses: for cacheOnly in passes {
        useCacheOnly = cacheOnly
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
                break manifestPasses
            } catch UpdaterError.cancelled {
                throw UpdaterError.cancelled
            } catch {
                manifestFailures.append("\(manifestURL): \(error)")
                if !cacheOnly { manifestErrors.append(error) }
                options.logger?.log("manifest_rejected", details: ["url": manifestURL, "cache_only": cacheOnly ? "yes" : "no", "error": String(describing: error)])
            }
        }
        }
        guard let fetched = fetchedCandidate, let verified = verifiedCandidate else {
            throw manifestFailure(errors: manifestErrors, detail: manifestFailures.joined(separator: "; "))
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
            discardPendingTransaction(state: &state)
            state.phase = state.stagedGeneration == nil ? .idle : .staged
            state.availableUpdate = nil
            state.retryAttempt = 0
            state.nextRetryAt = nil
            state.lastResult = "no_update"
            state.lastError = noUpdateReasonCode(reason) == "already_current" ? nil : noUpdateReasonCode(reason)
            try StateStore.saveState(state, layout: layout)
            let reasonCode = noUpdateReasonCode(reason)
            options.logger?.log("no_update", details: ["reason": reasonCode])
            return CheckOutcome(result: "no_update", state: state.phase, generation: state.stagedGeneration, reason: reasonCode)
        case .rollback(let rollback):
            discardPendingTransaction(state: &state)
            guard let activeGeneration = try activeGenerationNumber(),
                  let target = rollbackTargetGeneration(engineSerial: rollback.to.serial, excluding: activeGeneration) else {
                state.phase = state.stagedGeneration == nil ? .idle : .staged
                state.retryAttempt = 0
                state.nextRetryAt = nil
                state.lastResult = "no_update"
                state.lastError = "unsupported_entry"
                try StateStore.saveState(state, layout: layout)
                return CheckOutcome(result: "no_update", state: state.phase, engineSerial: rollback.to.serial, reason: "unsupported_entry")
            }
            if !state.quarantinedEngineSerials.contains(rollback.from.serial) {
                state.quarantinedEngineSerials.append(rollback.from.serial)
                state.quarantinedEngineSerials.sort()
                options.logger?.log("engine_quarantined", details: ["serial": String(rollback.from.serial), "reason": "remote_rollback"])
            }
            let record = RollbackState(
                id: UUID().uuidString.lowercased(),
                fromGeneration: activeGeneration,
                toGeneration: target.number,
                releaseID: target.metadata.releaseID,
                reason: "remote",
                startedAt: options.now()
            )
            state.phase = .rollingBack
            state.rollback = record
            state.stagedGeneration = nil
            state.stagedReleaseID = nil
            state.availableUpdate = nil
            state.retryAttempt = 0
            state.nextRetryAt = nil
            state.lastResult = "rollback_available"
            state.lastError = nil
            try StateStore.saveState(state, layout: layout)
            options.logger?.log("rollback_requested", details: ["from": String(activeGeneration), "to": String(target.number), "reason": "remote"])
            return CheckOutcome(
                result: "rollback_available",
                state: .rollingBack,
                engineSerial: rollback.to.serial,
                generation: target.number,
                reason: "rollback"
            )
        case .update(let candidate):
            let manifestKey = String(verified.manifest.serial)
            let refusedHashes = state.refusedAssetHashes[manifestKey] ?? []
            let mismatchAttempts = state.sha256MismatchAttempts[manifestKey] ?? [:]
            func assetRefused(_ pin: AssetPin) -> Bool {
                refusedHashes.contains(pin.sha256) || (mismatchAttempts[pin.sha256] ?? 0) >= 2
            }
            let enginePin = AssetPin(asset: candidate.engine.asset)
            let runtimePin = AssetPin(asset: candidate.runtime.asset)
            let engineRefused = !FileManager.default.fileExists(atPath: layout.engineDirectory(serial: candidate.engine.serial).path) && assetRefused(enginePin)
            let runtimeRefused = !FileManager.default.fileExists(atPath: layout.runtimeDirectory(serial: candidate.runtime.serial).path) && assetRefused(runtimePin)
            if engineRefused || runtimeRefused {
                state.phase = state.stagedGeneration == nil ? .idle : .staged
                state.lastResult = "no_update"
                state.lastError = "verification_refused"
                try StateStore.saveState(state, layout: layout)
                options.logger?.log("refused_asset_skipped", details: ["serial": String(verified.manifest.serial)])
                return CheckOutcome(result: "no_update", state: state.phase, engineSerial: candidate.engine.serial, reason: "verification_refused")
            }
            if state.quarantinedEngineSerials.contains(candidate.engine.serial) || state.quarantinedRuntimeSerials.contains(candidate.runtime.serial) {
                discardPendingTransaction(state: &state)
                state.phase = state.stagedGeneration == nil ? .idle : .staged
                state.availableUpdate = nil
                state.retryAttempt = 0
                state.nextRetryAt = nil
                state.lastResult = "no_update"
                state.lastError = "quarantined"
                try StateStore.saveState(state, layout: layout)
                options.logger?.log("update_skipped_quarantined", details: [
                    "engine": String(candidate.engine.serial),
                    "runtime": String(candidate.runtime.serial)
                ])
                return CheckOutcome(result: "no_update", state: state.phase, engineSerial: candidate.engine.serial, reason: "quarantined")
            }
            if let stagedGeneration = state.stagedGeneration,
               let staged = try? generationMetadata(number: stagedGeneration),
               staged.engineSerial >= candidate.engine.serial,
               staged.runtimeSerial >= candidate.runtime.serial {
                discardPendingTransaction(state: &state)
                state.phase = .staged
                state.availableUpdate = nil
                state.lastResult = "staged"
                state.lastError = nil
                state.retryAttempt = 0
                state.nextRetryAt = nil
                try StateStore.saveState(state, layout: layout)
                return CheckOutcome(
                    result: "staged",
                    state: .staged,
                    releaseID: state.stagedReleaseID,
                    engineSerial: staged.engineSerial,
                    runtimeSerial: staged.runtimeSerial,
                    generation: stagedGeneration
                )
            }
            let display = ReleaseDisplayMetadata(release: candidate.release)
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
            if let pending = state.transaction, !transaction(pending, matches: candidate) {
                discardPendingTransaction(state: &state)
            }
            if noStage {
                if state.transaction == nil {
                    state.phase = state.stagedGeneration == nil ? .idle : .staged
                }
                state.availableUpdate = available
                state.retryAttempt = 0
                state.nextRetryAt = nil
                state.lastResult = "available"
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
            if var pending = state.transaction {
                try refresh(&pending, candidate: candidate, envelope: fetched.data, verified: verified)
                state.availableUpdate = available
                state.phase = pending.assets.allSatisfy(\.downloadComplete) ? .verifying : .downloading
                try saveTransactionState(state: &state, transaction: &pending)
                options.logger?.log("transaction_resumed", transaction: pending.id, details: ["phase": state.phase.rawValue])
                return try await runTransaction(state: &state) { state in
                    var transaction = pending
                    return try await self.processTransaction(state: &state, transaction: &transaction)
                }
            }
            return try await runTransaction(state: &state) { state in
                try await self.beginTransaction(candidate: candidate, envelope: fetched.data, verified: verified, available: available, state: &state)
            }
        }
    }

    private func runTransaction(state: inout UpdateState, _ body: (inout UpdateState) async throws -> CheckOutcome) async throws -> CheckOutcome {
        do {
            return try await body(&state)
        } catch UpdaterError.cancelled {
            throw UpdaterError.cancelled
        } catch let error as DownloadInterruption {
            throw error
        } catch let error as SimulatedCrash {
            throw error
        } catch let error as DiskSpacePreflightFailure {
            throw error
        } catch {
            throw TransactionFailure(underlying: error)
        }
    }

    private func transaction(_ transaction: UpdateTransaction, matches candidate: UpdateCandidate) -> Bool {
        guard transaction.targetEngineSerial == candidate.engine.serial,
              transaction.targetRuntimeSerial == candidate.runtime.serial else { return false }
        return transaction.assets.allSatisfy { asset in
            let fresh = AssetPin(asset: asset.kind == .engine ? candidate.engine.asset : candidate.runtime.asset)
            let expectedSerial = asset.kind == .engine ? candidate.engine.serial : candidate.runtime.serial
            return asset.serial == expectedSerial && asset.pin.pinsSameContent(as: fresh)
        }
    }

    private func refresh(_ transaction: inout UpdateTransaction, candidate: UpdateCandidate, envelope: Data, verified: VerifiedManifest) throws {
        try AtomicFileWriter.write(envelope, to: URL(fileURLWithPath: transaction.manifestEnvelopeFile), mode: 0o600)
        transaction.releaseID = candidate.release.id
        transaction.manifestSerial = verified.manifest.serial
        for index in transaction.assets.indices {
            let asset = transaction.assets[index]
            transaction.assets[index].pin = AssetPin(asset: asset.kind == .engine ? candidate.engine.asset : candidate.runtime.asset)
        }
    }

    private func transactionDirectory(_ transaction: UpdateTransaction) -> URL {
        layout.stagingDirectory.appendingPathComponent(transaction.id, isDirectory: true)
    }

    private func transactionIsInsideStaging(_ transaction: UpdateTransaction) -> Bool {
        guard UUID(uuidString: transaction.id) != nil else { return false }
        let directory = transactionDirectory(transaction).standardizedFileURL.path
        func isDirectChild(_ path: String) -> Bool {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let name = url.lastPathComponent
            return !name.isEmpty && name != "." && name != ".." && url.deletingLastPathComponent().path == directory
        }
        return isDirectChild(transaction.manifestEnvelopeFile) &&
            transaction.assets.allSatisfy { isDirectChild($0.partFile) && isDirectChild($0.extractDirectory) }
    }

    private func discardPendingTransaction(state: inout UpdateState) {
        guard let transaction = state.transaction else { return }
        if transactionIsInsideStaging(transaction) {
            try? FileManager.default.removeItem(at: transactionDirectory(transaction))
        }
        state.transaction = nil
        options.logger?.log("transaction_discarded", transaction: transaction.id)
    }

    private func manifestFailure(errors: [Error], detail: String) -> UpdaterError {
        if !errors.isEmpty, errors.allSatisfy(HTTPClient.isOfflineError) {
            return .offline(detail)
        }
        let expired = errors.contains { error in
            guard let verification = error as? ManifestVerificationError else { return false }
            return verification == .manifestExpired || verification == .delegationExpired
        }
        return expired ? .manifestExpired(detail) : .manifestUnavailable(detail)
    }

    private func beginTransaction(candidate: UpdateCandidate, envelope: Data, verified: VerifiedManifest, available: AvailableUpdate, state: inout UpdateState) async throws -> CheckOutcome {
        let generation = try nextGenerationNumber()
        let transactionID = UUID().uuidString.lowercased()
        let transactionDirectory = layout.stagingDirectory.appendingPathComponent(transactionID, isDirectory: true)
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let envelopeFile = transactionDirectory.appendingPathComponent("manifest-envelope.json")
        try AtomicFileWriter.write(envelope, to: envelopeFile, mode: 0o600)

        var assets: [TransactionAsset] = []
        if !FileManager.default.fileExists(atPath: layout.engineDirectory(serial: candidate.engine.serial).path) {
            let pin = AssetPin(asset: candidate.engine.asset)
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
            assets.append(TransactionAsset(
                kind: .runtime,
                serial: candidate.runtime.serial,
                pin: pin,
                partFile: transactionDirectory.appendingPathComponent("runtime-\(candidate.runtime.serial).zip.part").path,
                extractDirectory: transactionDirectory.appendingPathComponent("extracted-runtime-\(candidate.runtime.serial)", isDirectory: true).path
            ))
        }
        try ensureEnoughSpace(for: assets)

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
        state.lastResult = nil
        state.lastError = nil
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
        state.lastResult = nil
        state.lastError = nil
        options.logger?.log("transaction_resumed", transaction: transaction.id, details: ["phase": state.phase.rawValue])
        return try await processTransaction(state: &state, transaction: &transaction)
    }

    private func processTransaction(state: inout UpdateState, transaction: inout UpdateTransaction) async throws -> CheckOutcome {
        for asset in transaction.assets where !asset.extractionComplete {
            try? FileUtilities.removeItemIfExists(at: URL(fileURLWithPath: asset.extractDirectory, isDirectory: true))
        }
        try ensureEnoughSpace(for: transaction.assets)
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
            } catch let error as UpdaterError {
                if case .sha256Mismatch = error {
                    throw AssetVerificationFailure(assetHash: asset.pin.sha256, underlying: error)
                }
                if isDownloadInterruption(error) {
                    throw DownloadInterruption(underlying: error)
                }
                throw error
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
                throw AssetVerificationFailure(assetHash: asset.pin.sha256, underlying: UpdaterError.sha256Mismatch(path: partFile.path))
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
                do {
                    try FileUtilities.extractZip(URL(fileURLWithPath: asset.partFile), into: extractDirectory, expectedUnpackedBytes: asset.pin.unpackedSize)
                } catch let error as UnpackedSizeCapExceeded {
                    throw UpdaterError.unpackedSizeExceeded(kind: asset.kind, serial: asset.serial, expected: error.expected, actual: error.actual)
                }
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
                do {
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
                } catch {
                    throw AssetVerificationFailure(assetHash: asset.pin.sha256, underlying: error)
                }
                asset.verificationComplete = true
                transaction.assets[index] = asset
                try saveTransactionState(state: &state, transaction: &transaction)
                eventEmitter?.emit("verify_progress", fields: ["fraction": baseFraction + step * 0.75])
            }

            if !asset.installedInStore {
                try StoreValidator.createDirectory(finalDirectory.deletingLastPathComponent())
                let extractDirectory = URL(fileURLWithPath: asset.extractDirectory, isDirectory: true)
                let installSource = try preparedInstallSource(asset: asset, extractDirectory: extractDirectory)
                if !FileManager.default.fileExists(atPath: finalDirectory.path) {
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installSource.path)
                    try FileManager.default.moveItem(at: installSource, to: finalDirectory)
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

    private func ensureEnoughSpace(for assets: [TransactionAsset]) throws {
        var requiredSpace: UInt64 = 500 * 1024 * 1024
        for asset in assets where !asset.installedInStore {
            if !asset.downloadComplete {
                let partSize = (try? FileUtilities.fileSize(at: URL(fileURLWithPath: asset.partFile))) ?? 0
                requiredSpace += asset.pin.size - min(partSize, asset.pin.size)
            }
            if !asset.extractionComplete {
                requiredSpace += asset.pin.unpackedSize
            }
        }
        let availableCapacity = availableCapacityOverride ?? FileUtilities.volumeAvailableCapacity(at: layout.root)
        guard availableCapacity >= requiredSpace else {
            throw DiskSpacePreflightFailure(underlying: UpdaterError.notEnoughDiskSpace(required: requiredSpace, available: availableCapacity))
        }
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
        let wrapper = extractDirectory.deletingLastPathComponent().appendingPathComponent("install-engine-\(asset.serial)", isDirectory: true)
        let wrappedFramework = wrapper.appendingPathComponent("ArcCore.framework", isDirectory: true)
        if !FileManager.default.fileExists(atPath: extractDirectory.path),
           FileManager.default.fileExists(atPath: wrappedFramework.appendingPathComponent("Versions/A/ArcCore").path) {
            return wrapper
        }
        let rootBinary = extractDirectory.appendingPathComponent("Versions/A/ArcCore")
        guard FileManager.default.fileExists(atPath: rootBinary.path) else {
            return extractDirectory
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
        let display = ReleaseDisplayMetadata(release: verified.manifest.release)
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
            try StoreValidator.createDirectory(layout.generationsDirectory)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagingGeneration.path)
            try FileManager.default.moveItem(at: stagingGeneration, to: finalGeneration)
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
        if let stored = state.channels[options.channel]?.manifestURLs, !stored.isEmpty {
            return UpdaterOptions.appendingCompiledInManifestURLs(to: stored, channel: options.channel)
        }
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
        case "staged": eventOutcome = "staged"
        case "available", "update_available", "rollback_available": eventOutcome = "available"
        case "cancelled": eventOutcome = "error"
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

    private func underlyingError(_ error: Error) -> Error {
        var current = error
        while true {
            if let wrapped = current as? DownloadInterruption {
                current = wrapped.underlying
            } else if let wrapped = current as? TransactionFailure {
                current = wrapped.underlying
            } else if let wrapped = current as? DiskSpacePreflightFailure {
                current = wrapped.underlying
            } else if let wrapped = current as? AssetVerificationFailure {
                current = wrapped.underlying
            } else {
                return current
            }
        }
    }

    private func errorReason(_ error: Error) -> String {
        let effectiveError = underlyingError(error)
        guard let updaterError = effectiveError as? UpdaterError else {
            if HTTPClient.isOutOfSpaceError(effectiveError) { return "low_disk_space" }
            if HTTPClient.isOfflineError(effectiveError) { return "offline" }
            return "download_failed"
        }
        switch updaterError {
        case .lockBusy: return "busy"
        case .invalidStore, .storeNotInitialized, .notOwner: return "not_owner"
        case .notEnoughDiskSpace: return "low_disk_space"
        case .manifestExpired: return "manifest_expired"
        case .offline: return "offline"
        case .manifestUnavailable: return "manifest_invalid"
        case .downloadFailed, .downloadSizeMismatch, .httpStatus, .unexpectedHTTPResponse: return "download_failed"
        case .sha256Mismatch: return "sha256_mismatch"
        case .treeHashMismatch: return "tree_hash_mismatch"
        case .unpackedSizeExceeded: return "unpacked_size_exceeded"
        case .processFailed: return "process_failed"
        case .verificationFailed: return "verification_failed"
        case .engineLoadCheckCrashed: return "engine_load_check_crashed"
        case .unsupportedAssetFormat: return "unsupported_asset_format"
        case .cancelled: return "cancelled"
        case .insecureURL, .forbiddenHost, .invalidURL: return "invalid_download_url"
        case .corruptState, .missingFile, .commandUnavailable: return "error"
        }
    }

    private func noUpdateReasonCode(_ reason: NoUpdateReason) -> String {
        switch reason {
        case .alreadyCurrent, .channelMismatch: return "already_current"
        case .held: return "held"
        case .outsideRollout: return "outside_rollout"
        case .unsupportedEntry: return "unsupported_entry"
        case .unsupportedArchitecture: return "architecture"
        case .macOSVersionTooOld: return "macos_too_old"
        case .unsupportedShellFormat: return "shell_format"
        case .unsupportedArcBuild: return "unsupported_arc_build"
        case .engineDowngrade, .chromiumDowngrade, .runtimeDowngrade, .runtimeRequirementNotMet, .unparseableInstalledVersion: return "already_current"
        }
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
        var active = stat()
        var candidate = stat()
        guard stat(layout.activeLink.path, &active) == 0 else {
            return errno != ENOENT
        }
        guard stat(layout.generationDirectory(number).path, &candidate) == 0 else { return false }
        return active.st_dev == candidate.st_dev && active.st_ino == candidate.st_ino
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
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path) else { return }
        let target = artifactDirectory(kind: kind, serial: serial)
        let linkName = kind == .engine ? "ArcCore.framework" : "Runtime"
        for name in names where Int(name) != nil {
            let generation = layout.generationsDirectory.appendingPathComponent(name)
            guard let metadata = try? StateStore.loadGenerationMetadata(at: generation.appendingPathComponent("generation.json")) else { return }
            if kind == .engine, metadata.engineSerial == serial { return }
            if kind == .runtime, metadata.runtimeSerial == serial { return }
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: generation.appendingPathComponent(linkName).path),
               destination.contains("/\(serial)/") || destination.hasSuffix("/\(serial)") {
                return
            }
        }
        if let active = try? FileManager.default.destinationOfSymbolicLink(atPath: layout.activeLink.path),
           !active.hasPrefix("Generations/") {
            return
        }
        try? FileManager.default.removeItem(at: target)
    }

    private func writeArtifactMetadataIfMissing(engine: EngineDescriptor, runtime: RuntimeDescriptor) throws {
        let engineFile = layout.engineDirectory(serial: engine.serial).appendingPathComponent("engine.json")
        if !FileManager.default.fileExists(atPath: engineFile.path) {
            let object: [String: Any] = [
                "serial": engine.serial,
                "name": engine.name,
                "chromium": engine.chromium,
                "arch": engine.architectures.map(\.rawValue),
                "min_macos": engine.minimumMacOS,
                "same_profile_as": engine.sameProfileAs,
                "external_framework": true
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
        state.lastResult = "error"
        state.lastError = "cancelled"
        state.phase = state.stagedGeneration == nil ? .idle : .staged
        try StateStore.saveState(state, layout: layout)
        options.logger?.log("check_cancelled", details: [:])
    }

    private func recordFailure(error: Error, state input: UpdateState) throws {
        var state = input
        let effectiveError = (error as? DownloadInterruption)?.underlying ?? (error as? TransactionFailure)?.underlying ?? error
        if let refusal = effectiveError as? AssetVerificationFailure,
           let serial = state.transaction?.manifestSerial {
            var crashRefusal = false
            var sha256Mismatch = false
            if let updaterError = refusal.underlying as? UpdaterError {
                if case .engineLoadCheckCrashed = updaterError { crashRefusal = true }
                if case .sha256Mismatch = updaterError { sha256Mismatch = true }
            }
            if !crashRefusal {
                let key = String(serial)
                let isOlder: (String) -> Bool = { UInt64($0).map { $0 < serial } ?? true }
                state.refusedAssetHashes = state.refusedAssetHashes.filter { !isOlder($0.key) }
                state.sha256MismatchAttempts = state.sha256MismatchAttempts.filter { !isOlder($0.key) }
                if sha256Mismatch {
                    var attempts = state.sha256MismatchAttempts[key] ?? [:]
                    let count = (attempts[refusal.assetHash] ?? 0) + 1
                    attempts[refusal.assetHash] = count
                    state.sha256MismatchAttempts[key] = attempts
                    options.logger?.log("sha256_mismatch_refusal", details: [
                        "serial": key,
                        "asset": refusal.assetHash,
                        "attempt": String(count)
                    ])
                    if count >= 2 {
                        var hashes = state.refusedAssetHashes[key] ?? []
                        if !hashes.contains(refusal.assetHash) {
                            hashes.append(refusal.assetHash)
                            hashes.sort()
                            state.refusedAssetHashes[key] = hashes
                        }
                        options.logger?.log("asset_refused", details: ["serial": key, "asset": refusal.assetHash, "reason": "sha256_mismatch_twice"])
                    }
                } else {
                    var hashes = state.refusedAssetHashes[key] ?? []
                    if !hashes.contains(refusal.assetHash) {
                        hashes.append(refusal.assetHash)
                        hashes.sort()
                        state.refusedAssetHashes[key] = hashes
                    }
                    options.logger?.log("asset_refused", details: ["serial": key, "asset": refusal.assetHash, "reason": errorReason(refusal.underlying)])
                }
            }
        }
        let verificationError = (effectiveError as? AssetVerificationFailure)?.underlying ?? effectiveError
        if let updaterError = verificationError as? UpdaterError,
           case .engineLoadCheckCrashed(let serial, let detail) = updaterError {
            let key = String(serial)
            let attempts = (state.engineLoadCrashAttempts[key] ?? 0) + 1
            state.engineLoadCrashAttempts[key] = attempts
            options.logger?.log("engine_load_check_failed", details: [
                "serial": key,
                "attempt": String(attempts),
                "detail": detail
            ])
            if attempts >= 2 && !state.quarantinedEngineSerials.contains(serial) {
                state.quarantinedEngineSerials.append(serial)
                state.quarantinedEngineSerials.sort()
                options.logger?.log("engine_quarantined", details: ["serial": key, "reason": "engine load check crashed twice"])
            }
        }
        state.lastCheckAt = options.now()
        state.lastResult = "error"
        state.lastError = errorReason(error)
        let delay: TimeInterval
        if options.backoffDelays.isEmpty {
            delay = 0
        } else {
            delay = options.backoffDelays[min(state.retryAttempt, options.backoffDelays.count - 1)]
        }
        state.retryAttempt += 1
        state.nextRetryAt = options.now().addingTimeInterval(delay)

        if error is TransactionFailure || HTTPClient.isOutOfSpaceError(error) {
            discardPendingTransaction(state: &state)
        }
        if state.stagedGeneration != nil {
            state.phase = .staged
        } else if let transaction = state.transaction {
            state.phase = transaction.assets.allSatisfy(\.downloadComplete) ? .verifying : .downloading
        } else {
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
        return Int(target.dropFirst("Generations/".count))
    }

    private func rollbackTargetGeneration(engineSerial: UInt64, excluding activeGeneration: Int) -> (number: Int, metadata: GenerationMetadata)? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: layout.generationsDirectory.path) else { return nil }
        for name in names.compactMap(Int.init).sorted(by: >) {
            guard name != activeGeneration else { continue }
            let directory = layout.generationDirectory(name)
            var status = stat()
            guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { continue }
            guard let metadata = try? generationMetadata(number: name), metadata.engineSerial == engineSerial else { continue }
            let engineLink = directory.appendingPathComponent("ArcCore.framework")
            let runtimeLink = directory.appendingPathComponent("Runtime")
            guard let engineTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: engineLink.path),
                  engineTarget == "../../Engines.noindex/\(metadata.engineSerial)/ArcCore.framework",
                  let runtimeTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: runtimeLink.path),
                  runtimeTarget == "../../Runtimes/\(metadata.runtimeSerial)" else { continue }
            var engineStatus = stat()
            var runtimeStatus = stat()
            let engineDirectory = layout.engineDirectory(serial: metadata.engineSerial)
            let runtimeDirectory = layout.runtimeDirectory(serial: metadata.runtimeSerial)
            guard lstat(engineDirectory.path, &engineStatus) == 0, engineStatus.st_mode & S_IFMT == S_IFDIR,
                  lstat(runtimeDirectory.path, &runtimeStatus) == 0, runtimeStatus.st_mode & S_IFMT == S_IFDIR else { continue }
            return (name, metadata)
        }
        return nil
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
            case .downloadFailed, .offline:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }
}

struct DownloadInterruption: Error, CustomStringConvertible {
    let underlying: Error
    var description: String { String(describing: underlying) }
}

struct AssetVerificationFailure: Error, CustomStringConvertible {
    let assetHash: String
    let underlying: Error
    var description: String { String(describing: underlying) }
}

struct TransactionFailure: Error, CustomStringConvertible {
    let underlying: Error
    var description: String { String(describing: underlying) }
}

struct DiskSpacePreflightFailure: Error, CustomStringConvertible {
    let underlying: Error
    var description: String { String(describing: underlying) }
}
