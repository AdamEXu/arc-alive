import Foundation

public struct ReleaseKey: Equatable, Sendable {
    public let keyID: String
    public let publicKey: Ed25519PublicKey
}

public struct DelegationPayload: Equatable, Sendable {
    public let version: UInt64
    public let issued: Date
    public let expires: Date
    public let releaseKeys: [ReleaseKey]
    public let revokedKeyIDs: Set<String>
}

public enum AssetFormat: RawRepresentable, Codable, Equatable, Sendable {
    case zip
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "zip": self = .zip
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .zip: "zip"
        case .unknown(let value): value
        }
    }

    public var isSupported: Bool {
        switch self {
        case .zip: true
        case .unknown: false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum SignerKind: RawRepresentable, Codable, Equatable, Sendable {
    case selfSigned
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "self-signed": self = .selfSigned
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .selfSigned: "self-signed"
        case .unknown(let value): value
        }
    }

    public var isSupported: Bool {
        switch self {
        case .selfSigned: true
        case .unknown: false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum CPUArchitecture: RawRepresentable, Codable, Equatable, Sendable {
    case arm64
    case x86_64
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "arm64": self = .arm64
        case "x86_64": self = .x86_64
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .arm64: "arm64"
        case .x86_64: "x86_64"
        case .unknown(let value): value
        }
    }

    public var isSupported: Bool {
        switch self {
        case .arm64, .x86_64: true
        case .unknown: false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct SignerRequirement: Equatable, Sendable {
    public let kind: SignerKind
    public let certificateSHA1: String
}

public struct AssetDescriptor: Equatable, Sendable {
    public let urls: [String]
    public let format: AssetFormat
    public let size: UInt64
    public let sha256: String
    public let unpackedSize: UInt64
    public let treeSHA256: String
    public let signer: SignerRequirement

    public var isSupported: Bool {
        format.isSupported && signer.kind.isSupported
    }
}

public struct EngineRequirements: Equatable, Sendable {
    public let runtimeMinimum: UInt64
    public let shellFormats: [Int]
    public let arcBuilds: [UInt64]
}

public struct EngineDescriptor: Equatable, Sendable {
    public let serial: UInt64
    public let name: String
    public let chromium: String
    public let architectures: [CPUArchitecture]
    public let minimumMacOS: String
    public let requires: EngineRequirements
    public let sameProfileAs: [UInt64]
    public let asset: AssetDescriptor

    public var isSupported: Bool {
        asset.isSupported && architectures.allSatisfy(\.isSupported)
    }
}

public struct RuntimeRequirements: Equatable, Sendable {
    public let shellFormats: [Int]
}

public struct RuntimeDescriptor: Equatable, Sendable {
    public let serial: UInt64
    public let version: String
    public let requires: RuntimeRequirements
    public let asset: AssetDescriptor

    public var isSupported: Bool {
        asset.isSupported
    }
}

public struct ReleaseDescriptor: Equatable, Sendable {
    public static let defaultNotesURL = UpdateEndpoints.defaultReleaseNotesURL

    public let id: String
    public let engineSerial: UInt64
    public let runtimeSerial: UInt64
    public let rolloutPercent: Int
    public let rolloutAppliesToManualChecks: Bool
    public let critical: Bool
    public let build: UInt64
    public let title: String
    public let notesHTML: ReleaseNotesHTML?
    public let notesURL: URL
}

public struct RollbackDirective: Equatable, Sendable {
    public let from: UInt64
    public let to: UInt64
}

public struct ManifestPayload: Equatable, Sendable {
    public let schema: Int
    public let channel: String
    public let serial: UInt64
    public let issued: Date
    public let expires: Date
    public let manifestURLs: [String]
    public let infoURL: String
    public let installerURL: String
    public let release: ReleaseDescriptor
    public let engines: [EngineDescriptor]
    public let runtimes: [RuntimeDescriptor]
    public let holds: [UInt64]
    public let rollback: RollbackDirective?

    public func engine(serial: UInt64) -> EngineDescriptor? {
        engines.first { $0.serial == serial }
    }

    public func runtime(serial: UInt64) -> RuntimeDescriptor? {
        runtimes.first { $0.serial == serial }
    }
}

public struct VerifiedManifest: Equatable, Sendable {
    public let delegation: DelegationPayload
    public let manifest: ManifestPayload
    public let payloadData: Data
    public let signerKeyID: String

    public var delegationExpiresAt: Date {
        delegation.expires
    }
}
