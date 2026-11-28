import CryptoKit
import Foundation
import ArcAliveUpdateCore

public struct ReleasePrivateKey {
    public let kind: String
    public let keyID: String
    public let privateKey: Curve25519.Signing.PrivateKey
    public let publicKey: Ed25519PublicKey
}

public struct KeyCeremonyResult: Equatable, Sendable {
    public let rootKeyFiles: [String]
    public let releaseKeyFile: String
    public let rootPublicKeys: [String]
    public let rootKeyIDs: [String]
    public let releasePublicKey: String
    public let releaseKeyID: String
    public let trustAnchorsSwift: String
}

public struct DelegationSigningResult {
    public let version: UInt64
    public let issued: Date
    public let expires: Date
    public let releaseKeyIDs: [String]
    public let revokedKeyIDs: [String]
    public let signedObject: [String: Any]
    public let outputFile: String?
}

public enum KeyCeremony {
    public static func generate(
        outputDirectory: URL,
        repositoryRoot: URL? = nil,
        now: Date = Date()
    ) throws -> KeyCeremonyResult {
        let outputPath = canonicalPath(outputDirectory)
        let repositories = [
            repositoryRoot ?? findRepositoryRoot(containing: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)),
            findRepositoryRoot(containing: outputDirectory)
        ].compactMap { $0 }
        for repo in repositories {
            let repoPath = canonicalPath(repo)
            guard outputPath != repoPath, !outputPath.hasPrefix(repoPath + "/") else {
                throw ReleaseToolError.refusal("private keys must not be written inside the repository at \(repoPath)")
            }
        }

        let rootFileURLs = (1...2).map { outputDirectory.appendingPathComponent("root-\($0).ed25519.json") }
        let releaseFile = outputDirectory.appendingPathComponent("release.ed25519.json")
        for file in rootFileURLs + [releaseFile] where FileManager.default.fileExists(atPath: file.path) {
            throw ReleaseToolError.refusal("\(file.path) already exists; key files are never overwritten. Use an empty folder")
        }
        if !FileManager.default.fileExists(atPath: outputDirectory.path) {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let roots = try (1...2).map { index in
            try makeKeyMaterial(kind: "root\(index)", now: now)
        }
        let release = try makeKeyMaterial(kind: "release", now: now)
        let rootFiles = try zip(roots, rootFileURLs).map { material, file in
            try writeKeyFile(material, to: file)
            return file.path
        }
        try writeKeyFile(release, to: releaseFile)
        let rootPublicKeys = roots.map { $0.publicKey.base64Encoded }
        let trustAnchors = trustAnchorsSwift(rootPublicKeys)
        return KeyCeremonyResult(
            rootKeyFiles: rootFiles,
            releaseKeyFile: releaseFile.path,
            rootPublicKeys: rootPublicKeys,
            rootKeyIDs: roots.map { $0.keyID },
            releasePublicKey: release.publicKey.base64Encoded,
            releaseKeyID: release.keyID,
            trustAnchorsSwift: trustAnchors
        )
    }

    public static func signDelegation(
        rootKeyFile: URL,
        releaseKeyFiles: [URL],
        version: UInt64? = nil,
        bumpFrom: URL? = nil,
        lifetimeMonths: Int = 18,
        revokedKeyIDs: [String] = [],
        issued: Date = Date(),
        outputFile: URL? = nil
    ) throws -> DelegationSigningResult {
        guard !releaseKeyFiles.isEmpty else {
            throw ReleaseToolError.invalidInput("at least one release key is required")
        }
        guard (12...24).contains(lifetimeMonths) else {
            throw ReleaseToolError.invalidInput("delegation lifetime must be 12 to 24 months")
        }
        if version != nil, bumpFrom != nil {
            throw ReleaseToolError.invalidInput("use either --version or --bump-from, not both")
        }
        if version == nil, bumpFrom == nil {
            throw ReleaseToolError.usage("pass --bump-from with the currently published delegation or manifest envelope, or --version 1 for the very first delegation")
        }
        let root = try readPrivateKey(at: rootKeyFile, expectedKindPrefix: "root")
        let releaseKeys = try releaseKeyFiles.map { try readPrivateKey(at: $0, expectedKindPrefix: "release") }
        var seen = Set<String>()
        for key in releaseKeys {
            guard seen.insert(key.keyID).inserted else {
                throw ReleaseToolError.invalidInput("duplicate release key id \(key.keyID)")
            }
        }
        for keyID in revokedKeyIDs {
            guard isLowercaseHex(keyID, length: 8) else {
                throw ReleaseToolError.invalidInput("revoked key id must be eight lowercase hex characters: \(keyID)")
            }
            guard !seen.contains(keyID) else {
                throw ReleaseToolError.invalidInput("revoked key id \(keyID) is also delegated")
            }
        }

        let delegationVersion: UInt64
        var revoked = revokedKeyIDs
        if let bumpFrom {
            let previous = try delegationPayloadObject(at: bumpFrom)
            guard let previousVersion = uint64Value(previous["version"]) else {
                throw ReleaseToolError.invalidInput("previous delegation has no positive integer version")
            }
            delegationVersion = previousVersion + 1
            let previousRevoked = previous["revoked"] as? [String] ?? []
            for keyID in previousRevoked where !revoked.contains(keyID) {
                guard !seen.contains(keyID) else {
                    throw ReleaseToolError.invalidInput("release key \(keyID) was revoked by the previous delegation and cannot be delegated again")
                }
                revoked.append(keyID)
            }
        } else {
            delegationVersion = version ?? 1
        }
        revoked.sort()
        guard delegationVersion > 0 else {
            throw ReleaseToolError.invalidInput("delegation version must be positive")
        }

        let wholeSecond = Date(timeIntervalSince1970: floor(issued.timeIntervalSince1970))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let expires = calendar.date(byAdding: .month, value: lifetimeMonths, to: wholeSecond), expires > wholeSecond else {
            throw ReleaseToolError.invalidInput("delegation expiry must be after issuance")
        }
        let payload: [String: Any] = [
            "version": delegationVersion,
            "issued": RFC3339.format(wholeSecond),
            "expires": RFC3339.format(expires),
            "release_keys": releaseKeys.map { key in
                [
                    "keyid": key.keyID,
                    "ed25519": key.publicKey.base64Encoded
                ] as [String: Any]
            },
            "revoked": revoked
        ]
        let payloadData = try CanonicalJSON.encode(payload)
        let signature = try root.privateKey.signature(for: payloadData)
        let signed: [String: Any] = [
            "payload": payloadData.base64EncodedString(),
            "sig": signature.base64EncodedString()
        ]
        if let outputFile {
            try ReleaseFileUtilities.atomicWrite(CanonicalJSON.encode(signed), to: outputFile)
        }
        return DelegationSigningResult(
            version: delegationVersion,
            issued: wholeSecond,
            expires: expires,
            releaseKeyIDs: releaseKeys.map(\.keyID),
            revokedKeyIDs: revoked,
            signedObject: signed,
            outputFile: outputFile?.path
        )
    }

    public static func readPrivateKey(at url: URL, expectedKindPrefix: String? = nil) throws -> ReleasePrivateKey {
        if let mode = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber,
           mode.intValue & 0o077 != 0 {
            throw ReleaseToolError.refusal("key file \(url.path) is readable by other users; run chmod 600 on it")
        }
        let object = try ReleaseJSON.object(at: url, label: "key file")
        guard (object["format"] as? NSNumber)?.intValue == 1 else {
            throw ReleaseToolError.invalidInput("key file \(url.path) must have format 1")
        }
        let kind = object["kind"] as? String ?? ""
        if let expectedKindPrefix {
            guard kind.hasPrefix(expectedKindPrefix) else {
                throw ReleaseToolError.invalidInput("key file \(url.path) is \(kind), not \(expectedKindPrefix)")
            }
        }
        guard let privateBase64 = object["ed25519_private"] as? String,
              let privateData = Data(base64Encoded: privateBase64) else {
            throw ReleaseToolError.invalidInput("key file \(url.path) has no valid ed25519_private value")
        }
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: privateData)
        let publicKey = try Ed25519PublicKey(rawRepresentation: privateKey.publicKey.rawRepresentation)
        if let storedPublic = object["ed25519_public"] as? String, storedPublic != publicKey.base64Encoded {
            throw ReleaseToolError.invalidInput("key file \(url.path) public key does not match the private key")
        }
        let keyID = object["keyid"] as? String ?? publicKey.suggestedKeyID
        guard keyID == publicKey.suggestedKeyID else {
            throw ReleaseToolError.invalidInput("key file \(url.path) key id does not match the public key")
        }
        return ReleasePrivateKey(kind: kind, keyID: keyID, privateKey: privateKey, publicKey: publicKey)
    }

    public static func trustAnchorsSwift(_ publicKeys: [String]) -> String {
        let entries = publicKeys.map { "        try! Ed25519PublicKey(base64Encoded: \"\($0)\")" }.joined(separator: ",\n")
        return """
        public enum TrustAnchors {
            public static let production: [Ed25519PublicKey] = [
        \(entries)
            ]
        }
        """
    }

    public static func findRepositoryRoot(containing url: URL) -> URL? {
        var current = URL(fileURLWithPath: canonicalPath(url), isDirectory: true)
        while true {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) {
                return current
            }
            guard current.path != "/" else { return nil }
            current = current.deletingLastPathComponent().standardizedFileURL
        }
    }

    public static func canonicalPath(_ url: URL) -> String {
        var missing: [String] = []
        var current = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: current.path) {
            missing.insert(current.lastPathComponent, at: 0)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        var base = current.path
        var buffer = [CChar](repeating: 0, count: 4096)
        if realpath(current.path, &buffer) != nil {
            base = String(cString: buffer)
        }
        var result = URL(fileURLWithPath: base, isDirectory: true)
        for component in missing where component != "/" {
            result.appendPathComponent(component)
        }
        // Do not standardize again here: Foundation rewrites /private/tmp back to /tmp for existing paths.
        return result.path
    }

    static func delegationPayloadObject(at url: URL) throws -> [String: Any] {
        var object = try ReleaseJSON.object(at: url, label: "delegation")
        if let embedded = object["delegation"] as? [String: Any] {
            object = embedded
        }
        if let payloadBase64 = object["payload"] as? String,
           let payloadData = Data(base64Encoded: payloadBase64) {
            return try ReleaseJSON.object(from: payloadData, label: "signed delegation payload")
        }
        return object
    }

    static func uint64Value(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, number.uint64Value > 0 else { return nil }
        return number.uint64Value
    }

    static func isLowercaseHex(_ string: String, length: Int) -> Bool {
        guard string.count == length else { return false }
        return string.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) ||
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
        }
    }

    private static func makeKeyMaterial(kind: String, now: Date) throws -> (kind: String, keyID: String, privateKey: Curve25519.Signing.PrivateKey, publicKey: Ed25519PublicKey, created: Date) {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = try Ed25519PublicKey(rawRepresentation: privateKey.publicKey.rawRepresentation)
        return (kind, publicKey.suggestedKeyID, privateKey, publicKey, now)
    }

    private static func writeKeyFile(
        _ material: (kind: String, keyID: String, privateKey: Curve25519.Signing.PrivateKey, publicKey: Ed25519PublicKey, created: Date),
        to url: URL
    ) throws {
        let object: [String: Any] = [
            "format": 1,
            "kind": material.kind,
            "keyid": material.keyID,
            "ed25519_private": material.privateKey.rawRepresentation.base64EncodedString(),
            "ed25519_public": material.publicKey.base64Encoded,
            "created": RFC3339.format(Date(timeIntervalSince1970: floor(material.created.timeIntervalSince1970)))
        ]
        try ReleaseFileUtilities.writePrivateNewFile(CanonicalJSON.encode(object), to: url)
    }
}
