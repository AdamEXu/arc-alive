import Foundation
import ArcAliveUpdateCore

public enum HelperPhase: String, Codable, Equatable, Sendable {
    case idle
    case checking
    case downloading
    case verifying
    case staged
    case activating
    case probation
    case rollingBack = "rolling_back"
}

public enum ArtifactKind: String, Codable, Equatable, Sendable {
    case engine
    case runtime
}

public struct StoreMetadata: Codable, Equatable, Sendable {
    public var format: Int
    public var ownerUID: UInt32
    public var installID: String
    public var shellFormat: Int
    public var arcBuild: UInt64

    public init(format: Int = 1, ownerUID: UInt32, installID: String, shellFormat: Int = 2, arcBuild: UInt64 = 91_540) {
        self.format = format
        self.ownerUID = ownerUID
        self.installID = installID
        self.shellFormat = shellFormat
        self.arcBuild = arcBuild
    }

    enum CodingKeys: String, CodingKey {
        case format
        case ownerUID = "owner_uid"
        case installID = "install_id"
        case shellFormat = "shell_format"
        case arcBuild = "arc_build"
    }
}

public struct ChannelTrustState: Codable, Equatable, Sendable {
    public var highestManifestSerial: UInt64
    public var highestDelegationVersion: UInt64
    public var lastAcceptedManifestAt: Date?
    public var manifestURLs: [String]?

    public init(highestManifestSerial: UInt64 = 0, highestDelegationVersion: UInt64 = 0, lastAcceptedManifestAt: Date? = nil, manifestURLs: [String]? = nil) {
        self.highestManifestSerial = highestManifestSerial
        self.highestDelegationVersion = highestDelegationVersion
        self.lastAcceptedManifestAt = lastAcceptedManifestAt
        self.manifestURLs = manifestURLs
    }

    enum CodingKeys: String, CodingKey {
        case highestManifestSerial = "highest_manifest_serial"
        case highestDelegationVersion = "highest_delegation_version"
        case lastAcceptedManifestAt = "last_accepted_manifest_at"
        case manifestURLs = "manifest_urls"
    }
}

public struct AvailableUpdate: Codable, Equatable, Sendable {
    public var releaseID: String
    public var build: UInt64
    public var title: String
    public var critical: Bool
    public var engineName: String
    public var engineChromium: String
    public var runtimeVersion: String
    public var downloadBytes: UInt64
    public var foundAt: Date

    public init(releaseID: String, build: UInt64, title: String, critical: Bool, engineName: String, engineChromium: String, runtimeVersion: String, downloadBytes: UInt64, foundAt: Date) {
        self.releaseID = releaseID
        self.build = build
        self.title = title
        self.critical = critical
        self.engineName = engineName
        self.engineChromium = engineChromium
        self.runtimeVersion = runtimeVersion
        self.downloadBytes = downloadBytes
        self.foundAt = foundAt
    }

    enum CodingKeys: String, CodingKey {
        case releaseID = "release_id"
        case build
        case title
        case critical
        case engineName = "engine_name"
        case engineChromium = "engine_chromium"
        case runtimeVersion = "runtime_version"
        case downloadBytes = "download_bytes"
        case foundAt = "found_at"
    }
}

public struct AssetPin: Codable, Equatable, Sendable {
    public var urls: [String]
    public var format: String
    public var size: UInt64
    public var sha256: String
    public var unpackedSize: UInt64
    public var treeSHA256: String
    public var signerKind: String
    public var signerCertificateSHA1: String

    public init(asset: AssetDescriptor) {
        urls = asset.urls
        format = asset.format.rawValue
        size = asset.size
        sha256 = asset.sha256
        unpackedSize = asset.unpackedSize
        treeSHA256 = asset.treeSHA256
        signerKind = asset.signer.kind.rawValue
        signerCertificateSHA1 = asset.signer.certificateSHA1
    }

    func pinsSameContent(as other: AssetPin) -> Bool {
        format == other.format && size == other.size && sha256 == other.sha256 &&
            unpackedSize == other.unpackedSize && treeSHA256 == other.treeSHA256 &&
            signerKind == other.signerKind && signerCertificateSHA1 == other.signerCertificateSHA1
    }

    enum CodingKeys: String, CodingKey {
        case urls
        case format
        case size
        case sha256
        case unpackedSize = "unpacked_size"
        case treeSHA256 = "tree_sha256"
        case signerKind = "signer_kind"
        case signerCertificateSHA1 = "signer_certificate_sha1"
    }
}

public struct TransactionAsset: Codable, Equatable, Sendable {
    public var kind: ArtifactKind
    public var serial: UInt64
    public var pin: AssetPin
    public var partFile: String
    public var extractDirectory: String
    public var bytesDownloaded: UInt64
    public var downloadComplete: Bool
    public var extractionComplete: Bool
    public var verificationComplete: Bool
    public var installedInStore: Bool

    public init(kind: ArtifactKind, serial: UInt64, pin: AssetPin, partFile: String, extractDirectory: String) {
        self.kind = kind
        self.serial = serial
        self.pin = pin
        self.partFile = partFile
        self.extractDirectory = extractDirectory
        bytesDownloaded = 0
        downloadComplete = false
        extractionComplete = false
        verificationComplete = false
        installedInStore = false
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case serial
        case pin
        case partFile = "part_file"
        case extractDirectory = "extract_directory"
        case bytesDownloaded = "bytes_downloaded"
        case downloadComplete = "download_complete"
        case extractionComplete = "extraction_complete"
        case verificationComplete = "verification_complete"
        case installedInStore = "installed_in_store"
    }
}

public struct UpdateTransaction: Codable, Equatable, Sendable {
    public var id: String
    public var releaseID: String
    public var manifestSerial: UInt64
    public var targetEngineSerial: UInt64
    public var targetRuntimeSerial: UInt64
    public var generation: Int
    public var manifestEnvelopeFile: String
    public var assets: [TransactionAsset]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        releaseID: String,
        manifestSerial: UInt64,
        targetEngineSerial: UInt64,
        targetRuntimeSerial: UInt64,
        generation: Int,
        manifestEnvelopeFile: String,
        assets: [TransactionAsset],
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.releaseID = releaseID
        self.manifestSerial = manifestSerial
        self.targetEngineSerial = targetEngineSerial
        self.targetRuntimeSerial = targetRuntimeSerial
        self.generation = generation
        self.manifestEnvelopeFile = manifestEnvelopeFile
        self.assets = assets
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case releaseID = "release_id"
        case manifestSerial = "manifest_serial"
        case targetEngineSerial = "target_engine_serial"
        case targetRuntimeSerial = "target_runtime_serial"
        case generation
        case manifestEnvelopeFile = "manifest_envelope_file"
        case assets
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct ActivationState: Codable, Equatable, Sendable {
    public var id: String
    public var fromGeneration: Int
    public var toGeneration: Int
    public var fromEngineSerial: UInt64
    public var toEngineSerial: UInt64
    public var fromRuntimeSerial: UInt64
    public var toRuntimeSerial: UInt64
    public var releaseID: String?
    public var startedAt: Date
    public var activatedAt: Date?
    public var commitStartedAt: Date?
    public var launchCrashes: Int

    public init(id: String, fromGeneration: Int, toGeneration: Int, fromEngineSerial: UInt64, toEngineSerial: UInt64, fromRuntimeSerial: UInt64, toRuntimeSerial: UInt64, releaseID: String?, startedAt: Date, activatedAt: Date? = nil, commitStartedAt: Date? = nil, launchCrashes: Int = 0) {
        self.id = id
        self.fromGeneration = fromGeneration
        self.toGeneration = toGeneration
        self.fromEngineSerial = fromEngineSerial
        self.toEngineSerial = toEngineSerial
        self.fromRuntimeSerial = fromRuntimeSerial
        self.toRuntimeSerial = toRuntimeSerial
        self.releaseID = releaseID
        self.startedAt = startedAt
        self.activatedAt = activatedAt
        self.commitStartedAt = commitStartedAt
        self.launchCrashes = launchCrashes
    }

    enum CodingKeys: String, CodingKey {
        case id
        case fromGeneration = "from_generation"
        case toGeneration = "to_generation"
        case fromEngineSerial = "from_engine_serial"
        case toEngineSerial = "to_engine_serial"
        case fromRuntimeSerial = "from_runtime_serial"
        case toRuntimeSerial = "to_runtime_serial"
        case releaseID = "release_id"
        case startedAt = "started_at"
        case activatedAt = "activated_at"
        case commitStartedAt = "commit_started_at"
        case launchCrashes = "launch_crashes"
    }
}

public struct RollbackState: Codable, Equatable, Sendable {
    public var id: String
    public var fromGeneration: Int
    public var toGeneration: Int
    public var releaseID: String?
    public var reason: String
    public var startedAt: Date

    public init(id: String, fromGeneration: Int, toGeneration: Int, releaseID: String?, reason: String, startedAt: Date) {
        self.id = id
        self.fromGeneration = fromGeneration
        self.toGeneration = toGeneration
        self.releaseID = releaseID
        self.reason = reason
        self.startedAt = startedAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case fromGeneration = "from_generation"
        case toGeneration = "to_generation"
        case releaseID = "release_id"
        case reason
        case startedAt = "started_at"
    }
}

public struct UpdateState: Codable, Equatable, Sendable {
    public var version: Int
    public var phase: HelperPhase
    public var transaction: UpdateTransaction?
    public var channels: [String: ChannelTrustState]
    public var retryAttempt: Int
    public var nextRetryAt: Date?
    public var lastCheckAt: Date?
    public var lastNetworkCheckAt: Date?
    public var lastResult: String?
    public var lastError: String?
    public var stagedGeneration: Int?
    public var stagedReleaseID: String?
    public var availableUpdate: AvailableUpdate?
    public var quarantinedEngineSerials: [UInt64]
    public var quarantinedRuntimeSerials: [UInt64]
    public var engineLoadCrashAttempts: [String: Int]
    public var refusedAssetHashes: [String: [String]]
    public var sha256MismatchAttempts: [String: [String: Int]]
    public var previousGeneration: Int?
    public var activation: ActivationState?
    public var rollback: RollbackState?

    public init() {
        version = 1
        phase = .idle
        transaction = nil
        channels = [:]
        retryAttempt = 0
        nextRetryAt = nil
        lastCheckAt = nil
        lastNetworkCheckAt = nil
        lastResult = nil
        lastError = nil
        stagedGeneration = nil
        stagedReleaseID = nil
        availableUpdate = nil
        quarantinedEngineSerials = []
        quarantinedRuntimeSerials = []
        engineLoadCrashAttempts = [:]
        refusedAssetHashes = [:]
        sha256MismatchAttempts = [:]
        previousGeneration = nil
        activation = nil
        rollback = nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        phase = try container.decode(HelperPhase.self, forKey: .phase)
        transaction = try container.decodeIfPresent(UpdateTransaction.self, forKey: .transaction)
        channels = try container.decodeIfPresent([String: ChannelTrustState].self, forKey: .channels) ?? [:]
        retryAttempt = try container.decodeIfPresent(Int.self, forKey: .retryAttempt) ?? 0
        nextRetryAt = try container.decodeIfPresent(Date.self, forKey: .nextRetryAt)
        lastCheckAt = try container.decodeIfPresent(Date.self, forKey: .lastCheckAt)
        lastNetworkCheckAt = try container.decodeIfPresent(Date.self, forKey: .lastNetworkCheckAt)
        lastResult = try container.decodeIfPresent(String.self, forKey: .lastResult)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        stagedGeneration = try container.decodeIfPresent(Int.self, forKey: .stagedGeneration)
        stagedReleaseID = try container.decodeIfPresent(String.self, forKey: .stagedReleaseID)
        availableUpdate = try container.decodeIfPresent(AvailableUpdate.self, forKey: .availableUpdate)
        quarantinedEngineSerials = try container.decodeIfPresent([UInt64].self, forKey: .quarantinedEngineSerials) ?? []
        quarantinedRuntimeSerials = try container.decodeIfPresent([UInt64].self, forKey: .quarantinedRuntimeSerials) ?? []
        engineLoadCrashAttempts = try container.decodeIfPresent([String: Int].self, forKey: .engineLoadCrashAttempts) ?? [:]
        refusedAssetHashes = try container.decodeIfPresent([String: [String]].self, forKey: .refusedAssetHashes) ?? [:]
        sha256MismatchAttempts = try container.decodeIfPresent([String: [String: Int]].self, forKey: .sha256MismatchAttempts) ?? [:]
        previousGeneration = try container.decodeIfPresent(Int.self, forKey: .previousGeneration)
        activation = try container.decodeIfPresent(ActivationState.self, forKey: .activation)
        rollback = try container.decodeIfPresent(RollbackState.self, forKey: .rollback)
    }

    enum CodingKeys: String, CodingKey {
        case version
        case phase
        case transaction
        case channels
        case retryAttempt = "retry_attempt"
        case nextRetryAt = "next_retry_at"
        case lastCheckAt = "last_check_at"
        case lastNetworkCheckAt = "last_network_check_at"
        case lastResult = "last_result"
        case lastError = "last_error"
        case stagedGeneration = "staged_generation"
        case stagedReleaseID = "staged_release_id"
        case availableUpdate = "available"
        case quarantinedEngineSerials = "quarantined_engine_serials"
        case quarantinedRuntimeSerials = "quarantined_runtime_serials"
        case engineLoadCrashAttempts = "engine_load_crash_attempts"
        case refusedAssetHashes = "refused_asset_hashes"
        case sha256MismatchAttempts = "sha256_mismatch_attempts"
        case previousGeneration = "previous_generation"
        case activation
        case rollback
    }
}

public struct GenerationMetadata: Codable, Equatable, Sendable {
    public var version: Int
    public var engineSerial: UInt64
    public var engineName: String
    public var engineChromium: String
    public var runtimeSerial: UInt64
    public var runtimeVersion: String
    public var releaseID: String?
    public var releaseBuild: UInt64?
    public var releaseTitle: String?
    public var critical: Bool?
    public var createdAt: Date

    public init(engineSerial: UInt64, engineName: String, engineChromium: String, runtimeSerial: UInt64, runtimeVersion: String, releaseID: String? = nil, releaseBuild: UInt64? = nil, releaseTitle: String? = nil, critical: Bool? = nil, createdAt: Date) {
        version = 1
        self.engineSerial = engineSerial
        self.engineName = engineName
        self.engineChromium = engineChromium
        self.runtimeSerial = runtimeSerial
        self.runtimeVersion = runtimeVersion
        self.releaseID = releaseID
        self.releaseBuild = releaseBuild
        self.releaseTitle = releaseTitle
        self.critical = critical
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case version
        case engineSerial = "engine_serial"
        case engineName = "engine_name"
        case engineChromium = "engine_chromium"
        case runtimeSerial = "runtime_serial"
        case runtimeVersion = "runtime_version"
        case releaseID = "release_id"
        case releaseBuild = "release_build"
        case releaseTitle = "release_title"
        case critical
        case createdAt = "created_at"
    }
}

public enum UpdaterError: Error, CustomStringConvertible {
    case invalidStore(String)
    case corruptState(String)
    case lockBusy
    case insecureURL(String)
    case forbiddenHost(String)
    case invalidURL(String)
    case httpStatus(String, Int)
    case unexpectedHTTPResponse(String)
    case downloadSizeMismatch(expected: UInt64, actual: UInt64)
    case sha256Mismatch(path: String)
    case treeHashMismatch(kind: ArtifactKind, serial: UInt64)
    case unpackedSizeExceeded(kind: ArtifactKind, serial: UInt64, expected: UInt64, actual: UInt64)
    case processFailed(path: String, status: Int32, stderr: String)
    case missingFile(String)
    case notEnoughDiskSpace(required: UInt64, available: UInt64)
    case unsupportedAssetFormat(String)
    case verificationFailed(String)
    case engineLoadCheckCrashed(serial: UInt64, detail: String)
    case storeNotInitialized(String)
    case manifestUnavailable(String)
    case manifestExpired(String)
    case offline(String)
    case downloadFailed(String)
    case notOwner(String)
    case commandUnavailable(String)
    case cancelled

    var isOutOfSpace: Bool {
        if case .notEnoughDiskSpace = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .invalidStore(let detail): "invalid store: \(detail)"
        case .corruptState(let detail): "corrupt update state: \(detail)"
        case .lockBusy: "another update process is running"
        case .insecureURL(let url): "URL is not HTTPS: \(url)"
        case .forbiddenHost(let host): "update client may not use host \(host)"
        case .invalidURL(let url): "invalid URL: \(url)"
        case .httpStatus(let url, let status): "HTTP \(status) for \(url)"
        case .unexpectedHTTPResponse(let detail): "unexpected HTTP response: \(detail)"
        case .downloadSizeMismatch(let expected, let actual): "download size mismatch: expected \(expected), got \(actual)"
        case .sha256Mismatch(let path): "SHA-256 mismatch for \(path)"
        case .treeHashMismatch(let kind, let serial): "tree hash mismatch for \(kind.rawValue) \(serial)"
        case .unpackedSizeExceeded(let kind, let serial, let expected, let actual): "unpacked size cap exceeded for \(kind.rawValue) \(serial): expected at most \(expected), got \(actual)"
        case .processFailed(let path, let status, let stderr): "\(path) failed with status \(status): \(stderr)"
        case .missingFile(let path): "missing file: \(path)"
        case .notEnoughDiskSpace(let required, let available): "not enough disk space: need \(required) bytes, have \(available)"
        case .unsupportedAssetFormat(let format): "unsupported asset format \(format)"
        case .verificationFailed(let detail): "verification failed: \(detail)"
        case .engineLoadCheckCrashed(let serial, let detail): "engine load check crashed for engine \(serial): \(detail)"
        case .storeNotInitialized(let path): "store is not initialized at \(path)"
        case .manifestUnavailable(let detail): "no usable manifest: \(detail)"
        case .manifestExpired(let detail): "manifest expired: \(detail)"
        case .offline(let detail): "offline: \(detail)"
        case .downloadFailed(let detail): "download failed: \(detail)"
        case .notOwner(let detail): "store is not owned by this user: \(detail)"
        case .commandUnavailable(let command): "command is not implemented in U4: \(command)"
        case .cancelled: "cancelled"
        }
    }
}
