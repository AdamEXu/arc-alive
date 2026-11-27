import CryptoKit
import Foundation

public enum ManifestVerificationError: Error, Equatable, CustomStringConvertible {
    case malformedEnvelope(String)
    case malformedDelegation(String)
    case malformedManifest(String)
    case invalidBase64(String)
    case unsupportedEnvelopeVersion(Int)
    case unsupportedManifestSchema(Int)
    case invalidSignatureLength(String, Int)
    case delegationSignatureInvalid
    case delegationExpired
    case delegationVersionRollback(found: UInt64, minimum: UInt64)
    case manifestExpired
    case channelMismatch(expected: String, found: String)
    case manifestSerialRollback(found: UInt64, minimum: UInt64)
    case unknownReleaseKey(String)
    case revokedReleaseKey(String)
    case manifestSignatureInvalid(String)
    case invalidManifest(field: String, reason: String)

    public var description: String {
        switch self {
        case .malformedEnvelope(let detail): "malformed envelope: \(detail)"
        case .malformedDelegation(let detail): "malformed delegation: \(detail)"
        case .malformedManifest(let detail): "malformed manifest: \(detail)"
        case .invalidBase64(let field): "invalid base64 in \(field)"
        case .unsupportedEnvelopeVersion(let version): "unsupported envelope version \(version)"
        case .unsupportedManifestSchema(let schema): "unsupported manifest schema \(schema)"
        case .invalidSignatureLength(let field, let length): "invalid signature length \(length) in \(field)"
        case .delegationSignatureInvalid: "delegation signature invalid"
        case .delegationExpired: "delegation expired"
        case .delegationVersionRollback(let found, let minimum): "delegation version rollback from \(minimum) to \(found)"
        case .manifestExpired: "manifest expired"
        case .channelMismatch(let expected, let found): "manifest channel \(found) does not match \(expected)"
        case .manifestSerialRollback(let found, let minimum): "manifest serial rollback from \(minimum) to \(found)"
        case .unknownReleaseKey(let keyID): "unknown release key \(keyID)"
        case .revokedReleaseKey(let keyID): "revoked release key \(keyID)"
        case .manifestSignatureInvalid(let keyID): "manifest signature invalid for \(keyID)"
        case .invalidManifest(let field, let reason): "invalid manifest field \(field): \(reason)"
        }
    }
}

public struct VerificationContext: Equatable, Sendable {
    public var now: Date
    public var channel: String
    public var highestAcceptedManifestSerial: UInt64
    public var highestAcceptedDelegationVersion: UInt64

    public init(
        now: Date,
        channel: String,
        highestAcceptedManifestSerial: UInt64 = 0,
        highestAcceptedDelegationVersion: UInt64 = 0
    ) {
        self.now = now
        self.channel = channel
        self.highestAcceptedManifestSerial = highestAcceptedManifestSerial
        self.highestAcceptedDelegationVersion = highestAcceptedDelegationVersion
    }
}

public struct ManifestVerifier: Sendable {
    private let rootKeys: [Ed25519PublicKey]

    public init(rootKeys: [Ed25519PublicKey]) {
        self.rootKeys = rootKeys
    }

    public func verify(envelopeData: Data, context: VerificationContext) throws -> VerifiedManifest {
        let envelope = try decodeEnvelope(envelopeData)
        guard envelope.arcAliveUpdate == 1 else {
            throw ManifestVerificationError.unsupportedEnvelopeVersion(envelope.arcAliveUpdate)
        }

        let delegationData = try base64(envelope.delegation.payload, field: "delegation.payload")
        let delegationSignature = try signature(envelope.delegation.sig, field: "delegation.sig")
        try verifyDelegationSignature(delegationSignature, payload: delegationData)
        let delegation = try decodeDelegation(delegationData)

        if delegation.expires <= context.now {
            throw ManifestVerificationError.delegationExpired
        }
        if delegation.version < context.highestAcceptedDelegationVersion {
            throw ManifestVerificationError.delegationVersionRollback(
                found: delegation.version,
                minimum: context.highestAcceptedDelegationVersion
            )
        }

        let payloadData = try base64(envelope.payload, field: "payload")
        try verifyManifestSignatures(
            envelope.signatures,
            payload: payloadData,
            delegation: delegation
        )
        let manifest = try decodeManifest(payloadData)

        guard manifest.channel == context.channel else {
            throw ManifestVerificationError.channelMismatch(expected: context.channel, found: manifest.channel)
        }
        if manifest.expires <= context.now {
            throw ManifestVerificationError.manifestExpired
        }
        if manifest.serial < context.highestAcceptedManifestSerial {
            throw ManifestVerificationError.manifestSerialRollback(
                found: manifest.serial,
                minimum: context.highestAcceptedManifestSerial
            )
        }

        return VerifiedManifest(
            delegation: delegation,
            manifest: manifest,
            payloadData: payloadData,
            signerKeyID: envelope.signatures[0].keyID
        )
    }

    private func decodeEnvelope(_ data: Data) throws -> RawEnvelope {
        let raw: RawEnvelope
        do {
            raw = try JSONDecoder().decode(RawEnvelope.self, from: data)
        } catch {
            throw ManifestVerificationError.malformedEnvelope(String(describing: error))
        }
        if let problem = StrictJSON.problem(in: data) {
            throw ManifestVerificationError.malformedEnvelope(problem)
        }
        return raw
    }

    private func decodeDelegation(_ data: Data) throws -> DelegationPayload {
        let raw: RawDelegation
        do {
            raw = try JSONDecoder().decode(RawDelegation.self, from: data)
        } catch {
            throw ManifestVerificationError.malformedDelegation(String(describing: error))
        }
        if let problem = StrictJSON.problem(in: data) {
            throw ManifestVerificationError.malformedDelegation(problem)
        }
        guard let issued = RFC3339.parse(raw.issued) else {
            throw ManifestVerificationError.malformedDelegation("issued is not strict RFC 3339 UTC")
        }
        guard let expires = RFC3339.parse(raw.expires) else {
            throw ManifestVerificationError.malformedDelegation("expires is not strict RFC 3339 UTC")
        }
        guard expires > issued else {
            throw ManifestVerificationError.malformedDelegation("expires must be after issued")
        }
        guard raw.version > 0 else {
            throw ManifestVerificationError.malformedDelegation("version must be positive")
        }
        guard !raw.releaseKeys.isEmpty else {
            throw ManifestVerificationError.malformedDelegation("release_keys must not be empty")
        }

        var seen = Set<String>()
        var keys: [ReleaseKey] = []
        for rawKey in raw.releaseKeys {
            guard isValidKeyID(rawKey.keyID) else {
                throw ManifestVerificationError.malformedDelegation("keyid must be eight lowercase hex characters")
            }
            guard seen.insert(rawKey.keyID).inserted else {
                throw ManifestVerificationError.malformedDelegation("duplicate release keyid \(rawKey.keyID)")
            }
            guard let keyData = Data(base64Encoded: rawKey.ed25519) else {
                throw ManifestVerificationError.invalidBase64("delegation.release_keys.ed25519")
            }
            guard keyData.count == 32 else {
                throw ManifestVerificationError.malformedDelegation("release key must be 32 bytes")
            }
            keys.append(ReleaseKey(keyID: rawKey.keyID, publicKey: try Ed25519PublicKey(rawRepresentation: keyData)))
        }

        var revokedSeen = Set<String>()
        for keyID in raw.revoked {
            guard isValidKeyID(keyID) else {
                throw ManifestVerificationError.malformedDelegation("revoked keyid must be eight lowercase hex characters")
            }
            guard revokedSeen.insert(keyID).inserted else {
                throw ManifestVerificationError.malformedDelegation("duplicate revoked keyid \(keyID)")
            }
        }

        return DelegationPayload(
            version: raw.version,
            issued: issued,
            expires: expires,
            releaseKeys: keys,
            revokedKeyIDs: revokedSeen
        )
    }

    private func decodeManifest(_ data: Data) throws -> ManifestPayload {
        let raw: RawManifest
        do {
            raw = try JSONDecoder().decode(RawManifest.self, from: data)
        } catch {
            throw ManifestVerificationError.malformedManifest(String(describing: error))
        }
        if let problem = StrictJSON.problem(in: data) {
            throw ManifestVerificationError.malformedManifest(problem)
        }
        guard raw.schema == 1 else {
            throw ManifestVerificationError.unsupportedManifestSchema(raw.schema)
        }
        guard let issued = RFC3339.parse(raw.issued) else {
            throw ManifestVerificationError.invalidManifest(field: "issued", reason: "not strict RFC 3339 UTC")
        }
        guard let expires = RFC3339.parse(raw.expires) else {
            throw ManifestVerificationError.invalidManifest(field: "expires", reason: "not strict RFC 3339 UTC")
        }
        guard expires > issued else {
            throw ManifestVerificationError.invalidManifest(field: "expires", reason: "must be after issued")
        }
        guard raw.serial > 0 else {
            throw ManifestVerificationError.invalidManifest(field: "serial", reason: "must be positive")
        }
        guard !raw.channel.isEmpty else {
            throw ManifestVerificationError.invalidManifest(field: "channel", reason: "must not be empty")
        }
        try validateNonempty(raw.manifestURLs, field: "manifest_urls")
        try validateNonempty([raw.infoURL], field: "info_url")
        try validateNonempty([raw.installerURL], field: "installer_url")

        guard !raw.release.id.isEmpty else {
            throw ManifestVerificationError.invalidManifest(field: "release.id", reason: "must not be empty")
        }
        guard raw.release.rolloutPercent >= 0 && raw.release.rolloutPercent <= 100 else {
            throw ManifestVerificationError.invalidManifest(field: "release.rollout_percent", reason: "must be between 0 and 100")
        }
        let releaseDisplay = try validateReleaseDisplay(raw.release)

        let engines = try raw.engines.map { try validateEngine($0) }
        let runtimes = try raw.runtimes.map { try validateRuntime($0) }
        try validateUniqueSerials(engines.map(\.serial), field: "engines.serial")
        try validateUniqueSerials(runtimes.map(\.serial), field: "runtimes.serial")

        guard engines.contains(where: { $0.serial == raw.release.engine }) else {
            throw ManifestVerificationError.invalidManifest(field: "release.engine", reason: "no matching engine entry")
        }
        guard runtimes.contains(where: { $0.serial == raw.release.runtime }) else {
            throw ManifestVerificationError.invalidManifest(field: "release.runtime", reason: "no matching runtime entry")
        }

        for hold in raw.holds where hold == 0 {
            throw ManifestVerificationError.invalidManifest(field: "holds", reason: "serials must be positive")
        }

        var rollback: RollbackDirective?
        if let rawRollback = raw.rollback {
            guard rawRollback.from > 0, rawRollback.to > 0 else {
                throw ManifestVerificationError.invalidManifest(field: "rollback", reason: "serials must be positive")
            }
            guard engines.contains(where: { $0.serial == rawRollback.from }),
                  engines.contains(where: { $0.serial == rawRollback.to }) else {
                throw ManifestVerificationError.invalidManifest(field: "rollback", reason: "serials must have engine entries")
            }
            rollback = RollbackDirective(from: rawRollback.from, to: rawRollback.to)
        }

        return ManifestPayload(
            schema: raw.schema,
            channel: raw.channel,
            serial: raw.serial,
            issued: issued,
            expires: expires,
            manifestURLs: raw.manifestURLs,
            infoURL: raw.infoURL,
            installerURL: raw.installerURL,
            release: ReleaseDescriptor(
                id: raw.release.id,
                engineSerial: raw.release.engine,
                runtimeSerial: raw.release.runtime,
                rolloutPercent: raw.release.rolloutPercent,
                rolloutAppliesToManualChecks: raw.release.rolloutAppliesToManualChecks ?? false,
                critical: raw.release.critical,
                build: releaseDisplay.build,
                title: releaseDisplay.title,
                notesHTML: releaseDisplay.notesHTML,
                notesURL: releaseDisplay.notesURL
            ),
            engines: engines,
            runtimes: runtimes,
            holds: raw.holds,
            rollback: rollback
        )
    }

    private func validateReleaseDisplay(_ raw: RawRelease) throws -> (build: UInt64, title: String, notesHTML: ReleaseNotesHTML?, notesURL: URL) {
        if let build = raw.build, build == 0 {
            throw ManifestVerificationError.invalidManifest(field: "release.build", reason: "must be positive")
        }
        if let title = raw.title, title.isEmpty {
            throw ManifestVerificationError.invalidManifest(field: "release.title", reason: "must not be empty")
        }

        var notesHTML: ReleaseNotesHTML?
        if let rawNotesHTML = raw.notesHTML {
            do {
                notesHTML = try ReleaseNotesHTML(validating: rawNotesHTML)
            } catch {
                throw ManifestVerificationError.invalidManifest(field: "release.notes_html", reason: String(describing: error))
            }
        }

        let notesURL: URL
        if let rawNotesURL = raw.notesURL {
            guard !rawNotesURL.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }),
                  let components = URLComponents(string: rawNotesURL),
                  components.scheme?.lowercased() == "https",
                  let host = components.host,
                  !host.isEmpty,
                  let url = components.url else {
                throw ManifestVerificationError.invalidManifest(field: "release.notes_url", reason: "must be a valid https URL")
            }
            notesURL = url
        } else {
            notesURL = ReleaseDescriptor.defaultNotesURL
        }

        return (
            build: raw.build ?? raw.engine,
            title: raw.title ?? "Arc Alive \(raw.id)",
            notesHTML: notesHTML,
            notesURL: notesURL
        )
    }

    private func validateEngine(_ raw: RawEngine) throws -> EngineDescriptor {
        guard raw.serial > 0 else {
            throw ManifestVerificationError.invalidManifest(field: "engines.serial", reason: "must be positive")
        }
        guard !raw.name.isEmpty else {
            throw ManifestVerificationError.invalidManifest(field: "engines.name", reason: "must not be empty")
        }
        guard NumericVersion.components(raw.chromium)?.count == 4 else {
            throw ManifestVerificationError.invalidManifest(field: "engines.chromium", reason: "must be four numeric components")
        }
        guard !raw.arch.isEmpty, raw.arch.allSatisfy({ !$0.rawValue.isEmpty }) else {
            throw ManifestVerificationError.invalidManifest(field: "engines.arch", reason: "must list nonempty architecture names")
        }
        guard NumericVersion.components(raw.minMacOS) != nil else {
            throw ManifestVerificationError.invalidManifest(field: "engines.min_macos", reason: "must be numeric dotted version")
        }
        guard !raw.requires.shellFormats.isEmpty, raw.requires.shellFormats.allSatisfy({ $0 > 0 }) else {
            throw ManifestVerificationError.invalidManifest(field: "engines.requires.shell_formats", reason: "must list positive formats")
        }
        guard !raw.requires.arcBuilds.isEmpty, raw.requires.arcBuilds.allSatisfy({ $0 > 0 }) else {
            throw ManifestVerificationError.invalidManifest(field: "engines.requires.arc_builds", reason: "must list positive builds")
        }
        for serial in raw.sameProfileAs where serial == 0 {
            throw ManifestVerificationError.invalidManifest(field: "engines.same_profile_as", reason: "serials must be positive")
        }
        return EngineDescriptor(
            serial: raw.serial,
            name: raw.name,
            chromium: raw.chromium,
            architectures: raw.arch,
            minimumMacOS: raw.minMacOS,
            requires: EngineRequirements(
                runtimeMinimum: raw.requires.runtimeMin,
                shellFormats: raw.requires.shellFormats,
                arcBuilds: raw.requires.arcBuilds
            ),
            sameProfileAs: raw.sameProfileAs,
            asset: try validateAsset(raw.asset, field: "engines.asset")
        )
    }

    private func validateRuntime(_ raw: RawRuntime) throws -> RuntimeDescriptor {
        guard raw.serial > 0 else {
            throw ManifestVerificationError.invalidManifest(field: "runtimes.serial", reason: "must be positive")
        }
        guard !raw.version.isEmpty else {
            throw ManifestVerificationError.invalidManifest(field: "runtimes.version", reason: "must not be empty")
        }
        guard !raw.requires.shellFormats.isEmpty, raw.requires.shellFormats.allSatisfy({ $0 > 0 }) else {
            throw ManifestVerificationError.invalidManifest(field: "runtimes.requires.shell_formats", reason: "must list positive formats")
        }
        return RuntimeDescriptor(
            serial: raw.serial,
            version: raw.version,
            requires: RuntimeRequirements(shellFormats: raw.requires.shellFormats),
            asset: try validateAsset(raw.asset, field: "runtimes.asset")
        )
    }

    private func validateAsset(_ raw: RawAsset, field: String) throws -> AssetDescriptor {
        try validateNonempty(raw.urls, field: "\(field).urls")
        guard !raw.format.rawValue.isEmpty else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).format", reason: "must not be empty")
        }
        guard !raw.signer.kind.rawValue.isEmpty else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).signer.kind", reason: "must not be empty")
        }
        guard raw.size > 0 else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).size", reason: "must be positive")
        }
        guard raw.unpackedSize > 0 else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).unpacked_size", reason: "must be positive")
        }
        guard Hex.isLowercaseHex(raw.sha256, length: 64) else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).sha256", reason: "must be 64 lowercase hex characters")
        }
        guard Hex.isLowercaseHex(raw.treeSHA256, length: 64) else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).tree_sha256", reason: "must be 64 lowercase hex characters")
        }
        guard Hex.isLowercaseHex(raw.signer.certSHA1, length: 40) else {
            throw ManifestVerificationError.invalidManifest(field: "\(field).signer.cert_sha1", reason: "must be 40 lowercase hex characters")
        }
        return AssetDescriptor(
            urls: raw.urls,
            format: raw.format,
            size: raw.size,
            sha256: raw.sha256,
            unpackedSize: raw.unpackedSize,
            treeSHA256: raw.treeSHA256,
            signer: SignerRequirement(kind: raw.signer.kind, certificateSHA1: raw.signer.certSHA1)
        )
    }

    private func validateNonempty(_ values: [String], field: String) throws {
        guard !values.isEmpty, values.allSatisfy({ !$0.isEmpty }) else {
            throw ManifestVerificationError.invalidManifest(field: field, reason: "must contain nonempty strings")
        }
    }

    private func validateUniqueSerials(_ serials: [UInt64], field: String) throws {
        var seen = Set<UInt64>()
        for serial in serials where !seen.insert(serial).inserted {
            throw ManifestVerificationError.invalidManifest(field: field, reason: "duplicate serial \(serial)")
        }
    }

    private func verifyDelegationSignature(_ signature: Data, payload: Data) throws {
        for key in rootKeys {
            do {
                let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key.rawRepresentation)
                if publicKey.isValidSignature(signature, for: payload) {
                    return
                }
            } catch {
                continue
            }
        }
        throw ManifestVerificationError.delegationSignatureInvalid
    }

    private func verifyManifestSignatures(
        _ signatures: [RawSignature],
        payload: Data,
        delegation: DelegationPayload
    ) throws {
        guard !signatures.isEmpty else {
            throw ManifestVerificationError.malformedEnvelope("signatures must not be empty")
        }
        let keys = Dictionary(uniqueKeysWithValues: delegation.releaseKeys.map { ($0.keyID, $0.publicKey) })
        var seen = Set<String>()
        for rawSignature in signatures {
            guard isValidKeyID(rawSignature.keyID) else {
                throw ManifestVerificationError.malformedEnvelope("signature keyid must be eight lowercase hex characters")
            }
            guard seen.insert(rawSignature.keyID).inserted else {
                throw ManifestVerificationError.malformedEnvelope("duplicate signature keyid \(rawSignature.keyID)")
            }
            guard let key = keys[rawSignature.keyID] else {
                throw ManifestVerificationError.unknownReleaseKey(rawSignature.keyID)
            }
            guard !delegation.revokedKeyIDs.contains(rawSignature.keyID) else {
                throw ManifestVerificationError.revokedReleaseKey(rawSignature.keyID)
            }
            let signature = try signature(rawSignature.sig, field: "signatures.sig")
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key.rawRepresentation)
            guard publicKey.isValidSignature(signature, for: payload) else {
                throw ManifestVerificationError.manifestSignatureInvalid(rawSignature.keyID)
            }
        }
    }

    private func base64(_ string: String, field: String) throws -> Data {
        guard let data = Data(base64Encoded: string) else {
            throw ManifestVerificationError.invalidBase64(field)
        }
        return data
    }

    private func signature(_ string: String, field: String) throws -> Data {
        let data = try base64(string, field: field)
        guard data.count == 64 else {
            throw ManifestVerificationError.invalidSignatureLength(field, data.count)
        }
        return data
    }

    private func isValidKeyID(_ keyID: String) -> Bool {
        Hex.isLowercaseHex(keyID, length: 8)
    }
}

private struct RawEnvelope: Decodable {
    let arcAliveUpdate: Int
    let delegation: RawSignedPayload
    let payload: String
    let signatures: [RawSignature]

    enum CodingKeys: String, CodingKey {
        case arcAliveUpdate = "arc_alive_update"
        case delegation
        case payload
        case signatures
    }
}

private struct RawSignedPayload: Decodable {
    let payload: String
    let sig: String
}

private struct RawSignature: Decodable {
    let keyID: String
    let sig: String

    enum CodingKeys: String, CodingKey {
        case keyID = "keyid"
        case sig
    }
}

private struct RawDelegation: Decodable {
    let version: UInt64
    let issued: String
    let expires: String
    let releaseKeys: [RawReleaseKey]
    let revoked: [String]

    enum CodingKeys: String, CodingKey {
        case version
        case issued
        case expires
        case releaseKeys = "release_keys"
        case revoked
    }
}

private struct RawReleaseKey: Decodable {
    let keyID: String
    let ed25519: String

    enum CodingKeys: String, CodingKey {
        case keyID = "keyid"
        case ed25519
    }
}

private struct RawManifest: Decodable {
    let schema: Int
    let channel: String
    let serial: UInt64
    let issued: String
    let expires: String
    let manifestURLs: [String]
    let infoURL: String
    let installerURL: String
    let release: RawRelease
    let engines: [RawEngine]
    let runtimes: [RawRuntime]
    let holds: [UInt64]
    let rollback: RawRollback?

    enum CodingKeys: String, CodingKey {
        case schema
        case channel
        case serial
        case issued
        case expires
        case manifestURLs = "manifest_urls"
        case infoURL = "info_url"
        case installerURL = "installer_url"
        case release
        case engines
        case runtimes
        case holds
        case rollback
    }
}

private struct RawRelease: Decodable {
    let id: String
    let build: UInt64?
    let title: String?
    let notesHTML: String?
    let notesURL: String?
    let engine: UInt64
    let runtime: UInt64
    let rolloutPercent: Int
    let rolloutAppliesToManualChecks: Bool?
    let critical: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case build
        case title
        case notesHTML = "notes_html"
        case notesURL = "notes_url"
        case engine
        case runtime
        case rolloutPercent = "rollout_percent"
        case rolloutAppliesToManualChecks = "rollout_applies_to_manual_checks"
        case critical
    }
}

private struct RawEngine: Decodable {
    let serial: UInt64
    let name: String
    let chromium: String
    let arch: [CPUArchitecture]
    let minMacOS: String
    let requires: RawEngineRequirements
    let sameProfileAs: [UInt64]
    let asset: RawAsset

    enum CodingKeys: String, CodingKey {
        case serial
        case name
        case chromium
        case arch
        case minMacOS = "min_macos"
        case requires
        case sameProfileAs = "same_profile_as"
        case asset
    }
}

private struct RawEngineRequirements: Decodable {
    let runtimeMin: UInt64
    let shellFormats: [Int]
    let arcBuilds: [UInt64]

    enum CodingKeys: String, CodingKey {
        case runtimeMin = "runtime_min"
        case shellFormats = "shell_formats"
        case arcBuilds = "arc_builds"
    }
}

private struct RawRuntime: Decodable {
    let serial: UInt64
    let version: String
    let requires: RawRuntimeRequirements
    let asset: RawAsset

    enum CodingKeys: String, CodingKey {
        case serial
        case version
        case requires
        case asset
    }
}

private struct RawRuntimeRequirements: Decodable {
    let shellFormats: [Int]

    enum CodingKeys: String, CodingKey {
        case shellFormats = "shell_formats"
    }
}

private struct RawAsset: Decodable {
    let urls: [String]
    let format: AssetFormat
    let size: UInt64
    let sha256: String
    let unpackedSize: UInt64
    let treeSHA256: String
    let signer: RawSigner

    enum CodingKeys: String, CodingKey {
        case urls
        case format
        case size
        case sha256
        case unpackedSize = "unpacked_size"
        case treeSHA256 = "tree_sha256"
        case signer
    }
}

private struct RawSigner: Decodable {
    let kind: SignerKind
    let certSHA1: String

    enum CodingKeys: String, CodingKey {
        case kind
        case certSHA1 = "cert_sha1"
    }
}

private struct RawRollback: Decodable {
    let from: UInt64
    let to: UInt64
}
