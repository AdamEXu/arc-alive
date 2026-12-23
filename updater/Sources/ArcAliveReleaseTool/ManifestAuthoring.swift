import CryptoKit
import Foundation
import ArcAliveUpdateCore

public struct ManifestProposeOptions {
    public var descriptionFile: URL
    public var existingEnvelope: URL?
    public var serial: UInt64?
    public var issued: Date
    public var expires: Date?
    public var output: URL?
    public var dryRun: Bool
    public var initialRelease: Bool

    public init(descriptionFile: URL, existingEnvelope: URL? = nil, serial: UInt64? = nil, issued: Date = Date(), expires: Date? = nil, output: URL? = nil, dryRun: Bool = false, initialRelease: Bool = false) {
        self.descriptionFile = descriptionFile
        self.existingEnvelope = existingEnvelope
        self.serial = serial
        self.issued = issued
        self.expires = expires
        self.output = output
        self.dryRun = dryRun
        self.initialRelease = initialRelease
    }
}

public struct ManifestSignOptions {
    public var payloadFile: URL
    public var existingEnvelope: URL?
    public var delegationFile: URL
    public var releaseKeyFile: URL
    public var rootPublicKeys: [String]
    public var output: URL
    public var payloadOutput: URL?
    public var dryRun: Bool
    public var now: Date
    public var initialRelease: Bool

    public init(payloadFile: URL, existingEnvelope: URL? = nil, delegationFile: URL, releaseKeyFile: URL, rootPublicKeys: [String], output: URL, payloadOutput: URL? = nil, dryRun: Bool = false, now: Date = Date(), initialRelease: Bool = false) {
        self.payloadFile = payloadFile
        self.existingEnvelope = existingEnvelope
        self.delegationFile = delegationFile
        self.releaseKeyFile = releaseKeyFile
        self.rootPublicKeys = rootPublicKeys
        self.output = output
        self.payloadOutput = payloadOutput
        self.dryRun = dryRun
        self.now = now
        self.initialRelease = initialRelease
    }
}

public struct ManifestProposalResult {
    public let payload: [String: Any]
    public let payloadData: Data
    public let output: String?
    public let serial: UInt64
    public let channel: String
    public let dryRun: Bool
}

public struct ManifestSignResult {
    public let envelopeFile: String?
    public let payloadFile: String?
    public let serial: UInt64
    public let channel: String
    public let releaseID: String
    public let signerKeyID: String
    public let dryRun: Bool
    public let warnings: [String]
    public let rolloutPercent: Int
    public let rolloutAppliesToManualChecks: Bool
    public let engineSerial: UInt64
    public let runtimeSerial: UInt64
    public let holds: [UInt64]
    public let rollback: [String: UInt64]?
    public let delegationVersion: UInt64
    public let expires: Date
}

struct ExistingManifestInfo {
    var payload: [String: Any]
    var channel: String
    var serial: UInt64
    var releaseBuild: UInt64
    var releaseEngine: UInt64
    var releaseRuntime: UInt64
    var delegationVersion: UInt64
}

public enum ManifestAuthoring {
    static let minimumManifestLifetime: TimeInterval = 30 * 24 * 60 * 60
    static let delegationRenewalWindow: TimeInterval = 120 * 24 * 60 * 60

    public static func propose(_ options: ManifestProposeOptions) throws -> ManifestProposalResult {
        let issued = wholeSecond(options.issued)
        let descriptionObject = try ReleaseJSON.object(at: options.descriptionFile, label: "release description")
        let base = options.descriptionFile.deletingLastPathComponent()
        try requireExistingOrInitial(options.existingEnvelope, initialRelease: options.initialRelease)
        let existing = try options.existingEnvelope.map { try readExistingEnvelope(at: $0) }
        let built = try buildPayload(from: descriptionObject, base: base, existing: existing, requestedSerial: options.serial, issued: issued, expires: options.expires)
        let data = try CanonicalJSON.encode(built)
        if let output = options.output, !options.dryRun {
            try ReleaseFileUtilities.atomicWrite(data, to: output)
        }
        return ManifestProposalResult(
            payload: built,
            payloadData: data,
            output: options.dryRun ? nil : options.output?.path,
            serial: uint64(built["serial"]) ?? 0,
            channel: built["channel"] as? String ?? "",
            dryRun: options.dryRun
        )
    }

    public static func sign(_ options: ManifestSignOptions) throws -> ManifestSignResult {
        let payloadObject = try ReleaseJSON.object(at: options.payloadFile, label: "manifest payload")
        return try signPayload(payloadObject, options: options)
    }

    public static func update(descriptionFile: URL, existingEnvelope: URL?, delegationFile: URL, releaseKeyFile: URL, rootPublicKeys: [String], output: URL, payloadOutput: URL?, serial: UInt64?, expires: Date? = nil, dryRun: Bool, now: Date = Date(), initialRelease: Bool = false) throws -> ManifestSignResult {
        let proposal = try propose(ManifestProposeOptions(descriptionFile: descriptionFile, existingEnvelope: existingEnvelope, serial: serial, issued: now, expires: expires, output: nil, dryRun: true, initialRelease: initialRelease))
        let signOptions = ManifestSignOptions(payloadFile: descriptionFile, existingEnvelope: existingEnvelope, delegationFile: delegationFile, releaseKeyFile: releaseKeyFile, rootPublicKeys: rootPublicKeys, output: output, payloadOutput: payloadOutput, dryRun: dryRun, now: now, initialRelease: initialRelease)
        return try signPayload(proposal.payload, options: signOptions)
    }

    public static func mutate(existingEnvelope: URL, delegationFile: URL, releaseKeyFile: URL, rootPublicKeys: [String], output: URL, payloadOutput: URL?, rolloutPercent: Int?, holdSerials: [UInt64], channel: String?, serial: UInt64?, dryRun: Bool, now: Date = Date()) throws -> ManifestSignResult {
        let existing = try readExistingEnvelope(at: existingEnvelope)
        var payload = existing.payload
        if let channel, channel != existing.channel {
            throw ReleaseToolError.refusal("promote and hold keep the channel of --existing (\(existing.channel)); to publish this release on \(channel), run manifest update with a \(channel) description and --existing set to the current \(channel) envelope")
        }
        let oldSerial = uint64(payload["serial"]) ?? 0
        let newSerial = try safeSerial(requested: serial, existing: oldSerial, now: now)
        payload["serial"] = newSerial
        payload["issued"] = RFC3339.format(wholeSecond(now))
        payload["expires"] = RFC3339.format(wholeSecond(now).addingTimeInterval(60 * 24 * 60 * 60))
        var release = try requiredDictionary(payload["release"], field: "release")
        if let rolloutPercent {
            guard (0...100).contains(rolloutPercent) else { throw ReleaseToolError.invalidInput("rollout percent must be 0 to 100") }
            release["rollout_percent"] = rolloutPercent
        }
        payload["release"] = release
        if !holdSerials.isEmpty {
            var holds = try StrictValue.serialList(payload["holds"], field: "existing holds")
            for serial in holdSerials where !holds.contains(serial) {
                holds.append(serial)
            }
            payload["holds"] = holds.sorted()
        }
        let signOptions = ManifestSignOptions(payloadFile: existingEnvelope, existingEnvelope: existingEnvelope, delegationFile: delegationFile, releaseKeyFile: releaseKeyFile, rootPublicKeys: rootPublicKeys, output: output, payloadOutput: payloadOutput, dryRun: dryRun, now: now)
        return try signPayload(payload, options: signOptions)
    }

    static func signPayload(_ payloadObject: [String: Any], options: ManifestSignOptions) throws -> ManifestSignResult {
        try requireExistingOrInitial(options.existingEnvelope, initialRelease: options.initialRelease)
        if options.initialRelease, FileManager.default.fileExists(atPath: options.output.path) {
            throw ReleaseToolError.refusal("--initial cannot overwrite an existing channel manifest: \(options.output.path)")
        }
        let roots = try RootKeyResolution.resolve(options.rootPublicKeys)
        let existing = try options.existingEnvelope.map { try readExistingEnvelope(at: $0) }
        let payloadData = try CanonicalJSON.encode(payloadObject)
        guard let channel = payloadObject["channel"] as? String, !channel.isEmpty else {
            throw ReleaseToolError.invalidInput("manifest payload channel is missing")
        }
        guard let serial = uint64(payloadObject["serial"]), serial > 0 else {
            throw ReleaseToolError.invalidInput("manifest payload serial is missing")
        }
        if let existing {
            guard existing.channel == channel else {
                throw ReleaseToolError.refusal("--existing is the \(existing.channel) envelope but the payload is for \(channel); serials and targets are only comparable within one channel")
            }
            guard serial > existing.serial else {
                throw ReleaseToolError.refusal("manifest serial \(serial) would reuse or decrease the existing serial \(existing.serial)")
            }
            let release = try requiredDictionary(payloadObject["release"], field: "release")
            guard (uint64(release["build"]) ?? 0) >= existing.releaseBuild else {
                throw ReleaseToolError.refusal("release build must not decrease")
            }
            guard (uint64(release["engine"]) ?? 0) >= existing.releaseEngine else {
                throw ReleaseToolError.refusal("target engine serial must not decrease")
            }
            guard (uint64(release["runtime"]) ?? 0) >= existing.releaseRuntime else {
                throw ReleaseToolError.refusal("target runtime serial must not decrease")
            }
        }

        let releaseKey = try KeyCeremony.readPrivateKey(at: options.releaseKeyFile, expectedKindPrefix: "release")
        let signature = try releaseKey.privateKey.signature(for: payloadData)
        let delegationObject = try ReleaseJSON.object(at: options.delegationFile, label: "signed delegation")
        guard delegationObject["payload"] is String, delegationObject["sig"] is String else {
            throw ReleaseToolError.invalidInput("signed delegation must contain payload and sig")
        }
        let envelope: [String: Any] = [
            "arc_alive_update": 1,
            "delegation": delegationObject,
            "payload": payloadData.base64EncodedString(),
            "signatures": [[
                "keyid": releaseKey.keyID,
                "sig": signature.base64EncodedString()
            ]]
        ]
        let envelopeData = try CanonicalJSON.encode(envelope)
        let verified = try ManifestVerifier(rootKeys: roots).verify(
            envelopeData: envelopeData,
            context: VerificationContext(
                now: wholeSecond(options.now),
                channel: channel,
                highestAcceptedManifestSerial: existing?.serial ?? 0,
                highestAcceptedDelegationVersion: existing?.delegationVersion ?? 0
            )
        )
        let signedAt = wholeSecond(options.now)
        guard verified.manifest.expires.timeIntervalSince(signedAt) >= minimumManifestLifetime else {
            throw ReleaseToolError.refusal("manifest expires \(RFC3339.format(verified.manifest.expires)), less than 30 days after signing")
        }
        var warnings: [String] = []
        if verified.delegation.expires.timeIntervalSince(signedAt) < delegationRenewalWindow {
            warnings.append("delegation expires \(RFC3339.format(verified.delegation.expires)); renew it with a root key now (RELEASING.md section 2)")
        }
        let payloadOutput = options.payloadOutput ?? defaultPayloadOutput(for: options.output)
        if !options.dryRun {
            try ReleaseFileUtilities.atomicWrite(envelopeData, to: options.output)
            try ReleaseFileUtilities.atomicWrite(payloadData, to: payloadOutput)
        }
        return ManifestSignResult(
            envelopeFile: options.dryRun ? nil : options.output.path,
            payloadFile: options.dryRun ? nil : payloadOutput.path,
            serial: verified.manifest.serial,
            channel: channel,
            releaseID: verified.manifest.release.id,
            signerKeyID: verified.signerKeyID,
            dryRun: options.dryRun,
            warnings: warnings,
            rolloutPercent: verified.manifest.release.rolloutPercent,
            rolloutAppliesToManualChecks: verified.manifest.release.rolloutAppliesToManualChecks,
            engineSerial: verified.manifest.release.engineSerial,
            runtimeSerial: verified.manifest.release.runtimeSerial,
            holds: verified.manifest.holds,
            rollback: verified.manifest.rollback.map { ["from": $0.from, "to": $0.to] },
            delegationVersion: verified.delegation.version,
            expires: verified.manifest.expires
        )
    }

    static func buildPayload(from description: [String: Any], base: URL, existing: ExistingManifestInfo?, requestedSerial: UInt64?, issued: Date, expires: Date?) throws -> [String: Any] {
        let channel = try requiredString(description["channel"], field: "channel")
        guard channel == "stable" || channel == "beta" else { throw ReleaseToolError.invalidInput("channel must be stable or beta") }
        let releaseInput = try requiredDictionary(description["release"], field: "release")
        let releaseID = try requiredString(releaseInput["id"], field: "release.id")
        try validateReleaseID(releaseID)
        let build = try releaseBuild(releaseInput)
        let title = try requiredString(releaseInput["title"], field: "release.title")
        let notesFile = try requiredString(releaseInput["notes_html_file"], field: "release.notes_html_file")
        let notesURLText = try requiredString(releaseInput["notes_url"], field: "release.notes_url")
        let notesPath = resolvePath(notesFile, base: base)
        let notes = try ReleaseNotesRendering.htmlFragment(from: notesPath)
        let engineSerial = try requiredUInt64(releaseInput["engine"], field: "release.engine")
        let runtimeSerial = try requiredUInt64(releaseInput["runtime"], field: "release.runtime")
        guard releaseInput["rollout_percent"] != nil else {
            throw ReleaseToolError.invalidInput("release.rollout_percent is required")
        }
        let rollout = try StrictValue.rolloutPercent(releaseInput["rollout_percent"], field: "release.rollout_percent")
        let critical = try StrictValue.optionalBool(releaseInput["critical"], field: "release.critical", default: false)
        let rolloutAppliesToManualChecks = try StrictValue.optionalBool(releaseInput["rollout_applies_to_manual_checks"], field: "release.rollout_applies_to_manual_checks", default: false)
        let describedHolds = try StrictValue.serialList(description["holds"], field: "holds")
        var holds = describedHolds
        if let existing {
            for serial in try StrictValue.serialList(existing.payload["holds"], field: "existing holds") where !holds.contains(serial) {
                holds.append(serial)
            }
            if try StrictValue.optionalBool(description["clear_holds"], field: "clear_holds", default: false) {
                holds = describedHolds
            }
            let removed = try StrictValue.serialList(description["remove_holds"], field: "remove_holds")
            holds.removeAll { removed.contains($0) }
            holds.sort()
        }
        for target in [engineSerial, runtimeSerial] where holds.contains(target) && !describedHolds.contains(target) {
            throw ReleaseToolError.refusal("published hold \(target) is carried forward but is this release's target, so no client would install it; add it to remove_holds, or list it in holds to publish the release held")
        }
        let rollbackValue: Any = description.keys.contains("rollback") ? (description["rollback"] ?? NSNull()) : (existing?.payload["rollback"] ?? NSNull())
        if !description.keys.contains("rollback"), let carried = rollbackValue as? [String: Any],
           let from = uint64(carried["from"]), from == engineSerial {
            throw ReleaseToolError.refusal("published rollback from engine \(from) is carried forward but that engine is this release's target, so clients would treat it as held; set rollback to null or restate it in the description")
        }
        let serial = try safeSerial(requested: requestedSerial, existing: existing?.serial ?? 0, now: issued)
        if let existing {
            guard existing.channel == channel else {
                throw ReleaseToolError.refusal("--existing is the \(existing.channel) envelope but the description is for \(channel)")
            }
            guard build > existing.releaseBuild else {
                throw ReleaseToolError.refusal("release build \(build) would reuse or decrease the existing build \(existing.releaseBuild)")
            }
            guard engineSerial >= existing.releaseEngine else {
                throw ReleaseToolError.refusal("target engine serial must not decrease")
            }
            guard runtimeSerial >= existing.releaseRuntime else {
                throw ReleaseToolError.refusal("target runtime serial must not decrease")
            }
        }

        let engineEntries = try assetEntries(description: description, base: base, key: "engine_assets", targetSerial: engineSerial, existingEntries: existing?.payload["engines"] as? [[String: Any]] ?? [])
        let runtimeEntries = try assetEntries(description: description, base: base, key: "runtime_assets", targetSerial: runtimeSerial, existingEntries: existing?.payload["runtimes"] as? [[String: Any]] ?? [])
        let release: [String: Any] = [
            "id": releaseID,
            "build": build,
            "title": title,
            "notes_html": notes,
            "notes_url": notesURLText,
            "engine": engineSerial,
            "runtime": runtimeSerial,
            "rollout_percent": rollout,
            "rollout_applies_to_manual_checks": rolloutAppliesToManualChecks,
            "critical": critical
        ]
        let expiry = expires ?? issued.addingTimeInterval(60 * 24 * 60 * 60)
        return [
            "schema": 1,
            "channel": channel,
            "serial": serial,
            "issued": RFC3339.format(issued),
            "expires": RFC3339.format(wholeSecond(expiry)),
            "manifest_urls": description["manifest_urls"] as? [String] ?? UpdateEndpoints.compiledInManifestURLs(channel: channel),
            "info_url": description["info_url"] as? String ?? "https://github.com/AdamEXu/arc-alive/releases",
            "installer_url": description["installer_url"] as? String ?? "https://github.com/AdamEXu/arc-alive/releases/latest",
            "release": release,
            "engines": engineEntries,
            "runtimes": runtimeEntries,
            "holds": holds,
            "rollback": rollbackValue
        ]
    }

    static func assetEntries(description: [String: Any], base: URL, key: String, targetSerial: UInt64, existingEntries: [[String: Any]]) throws -> [[String: Any]] {
        guard let references = description[key] as? [[String: Any]], !references.isEmpty else {
            throw ReleaseToolError.invalidInput("\(key) must list asset metadata")
        }
        var fresh: [[String: Any]] = []
        for reference in references {
            let metadataPath = try requiredString(reference["metadata"], field: "\(key).metadata")
            var entry = try ReleaseJSON.object(at: resolvePath(metadataPath, base: base), label: "asset metadata")
            var asset = try requiredDictionary(entry["asset"], field: "asset")
            guard let urls = reference["urls"] as? [String], !urls.isEmpty else {
                throw ReleaseToolError.invalidInput("\(key) entry for \(metadataPath) needs nonempty urls")
            }
            for urlText in urls {
                guard let components = URLComponents(string: urlText),
                      components.scheme?.lowercased() == "https",
                      components.host?.lowercased() == "github.com" else {
                    throw ReleaseToolError.invalidInput("asset URLs must be HTTPS GitHub Release URLs: \(urlText)")
                }
            }
            asset["urls"] = urls
            entry["asset"] = asset
            fresh.append(entry)
        }
        guard fresh.contains(where: { uint64($0["serial"]) == targetSerial }) else {
            throw ReleaseToolError.invalidInput("\(key) has no metadata for target serial \(targetSerial)")
        }
        var merged = fresh
        for old in existingEntries {
            if let serial = uint64(old["serial"]), !merged.contains(where: { uint64($0["serial"]) == serial }) {
                merged.append(old)
            }
        }
        return Array(merged.prefix(2))
    }

    static func readExistingEnvelope(at url: URL) throws -> ExistingManifestInfo {
        let envelope = try ReleaseJSON.object(at: url, label: "existing manifest envelope")
        guard let payloadBase64 = envelope["payload"] as? String,
              let payloadData = Data(base64Encoded: payloadBase64) else {
            throw ReleaseToolError.invalidInput("existing manifest envelope has no valid payload")
        }
        let payload = try ReleaseJSON.object(from: payloadData, label: "existing manifest payload")
        var delegationVersion: UInt64 = 0
        if let delegation = envelope["delegation"] as? [String: Any],
           let delegationPayloadText = delegation["payload"] as? String,
           let delegationData = Data(base64Encoded: delegationPayloadText),
           let delegationPayload = try? ReleaseJSON.object(from: delegationData, label: "existing delegation") {
            delegationVersion = uint64(delegationPayload["version"]) ?? 0
        }
        let release = payload["release"] as? [String: Any] ?? [:]
        guard let channel = payload["channel"] as? String, !channel.isEmpty else {
            throw ReleaseToolError.invalidInput("existing manifest payload has no channel")
        }
        return ExistingManifestInfo(
            payload: payload,
            channel: channel,
            serial: uint64(payload["serial"]) ?? 0,
            releaseBuild: uint64(release["build"]) ?? uint64(release["engine"]) ?? 0,
            releaseEngine: uint64(release["engine"]) ?? 0,
            releaseRuntime: uint64(release["runtime"]) ?? 0,
            delegationVersion: delegationVersion
        )
    }

    static func requireExistingOrInitial(_ existing: URL?, initialRelease: Bool) throws {
        if existing == nil, !initialRelease {
            throw ReleaseToolError.usage("pass --existing with the currently published envelope for this channel, or --initial for the first manifest of a channel")
        }
        if existing != nil, initialRelease {
            throw ReleaseToolError.usage("--initial and --existing cannot be combined")
        }
    }

    static func safeSerial(requested: UInt64?, existing: UInt64, now: Date) throws -> UInt64 {
        let automatic = max(dateSerial(now), existing + 1)
        let serial = requested ?? automatic
        guard serial > existing else {
            throw ReleaseToolError.refusal("manifest serial \(serial) would reuse or decrease the existing serial \(existing)")
        }
        return serial
    }

    static func dateSerial(_ date: Date) -> UInt64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let year = UInt64(parts.year ?? 1970)
        let month = UInt64(parts.month ?? 1)
        let day = UInt64(parts.day ?? 1)
        return 30_000_000_000 + (year * 10_000 + month * 100 + day) * 100 + 1
    }

    static func validateReleaseID(_ value: String) throws {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let week = Int(parts[1]), (1...53).contains(week), Int(parts[2]) != nil else {
            throw ReleaseToolError.invalidInput("release id must have the form YYYY.WW.N")
        }
    }

    static func defaultPayloadOutput(for output: URL) -> URL {
        output.deletingPathExtension().appendingPathExtension("payload.json")
    }

    static func resolvePath(_ value: String, base: URL) -> URL {
        if value.hasPrefix("/") { return URL(fileURLWithPath: value) }
        return base.appendingPathComponent(value).standardizedFileURL
    }

    static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    static func requiredString(_ value: Any?, field: String) throws -> String {
        guard let string = value as? String, !string.isEmpty else {
            throw ReleaseToolError.invalidInput("\(field) must be a nonempty string")
        }
        return string
    }

    static func requiredDictionary(_ value: Any?, field: String) throws -> [String: Any] {
        guard let dictionary = value as? [String: Any] else {
            throw ReleaseToolError.invalidInput("\(field) must be an object")
        }
        return dictionary
    }

    static let releaseBuildBase: UInt64 = 100_000
    static let maximumReleaseSequence: UInt64 = 99_999

    // Arc shows release.build next to the release id ("v2026.48.1 (100003)") and
    // orders it against its own build number (at most 93916), so it is a short integer
    // derived from the release sequence rather than a date.
    static func releaseBuild(_ release: [String: Any]) throws -> UInt64 {
        let sequence = release["sequence"] == nil ? nil : try requiredUInt64(release["sequence"], field: "release.sequence")
        let build = release["build"] == nil ? nil : try requiredUInt64(release["build"], field: "release.build")
        if let sequence {
            guard sequence <= maximumReleaseSequence else {
                throw ReleaseToolError.invalidInput("release.sequence must be between 1 and \(maximumReleaseSequence)")
            }
            let derived = releaseBuildBase + sequence
            if let build, build != derived {
                throw ReleaseToolError.invalidInput("release.build \(build) does not match 100000 + release.sequence (\(derived))")
            }
            return derived
        }
        guard let build else {
            throw ReleaseToolError.invalidInput("release.sequence is required")
        }
        guard build > releaseBuildBase, build <= releaseBuildBase + maximumReleaseSequence else {
            throw ReleaseToolError.invalidInput("release.build must be 100000 + release.sequence; give release.sequence instead of \(build)")
        }
        return build
    }

    static func requiredUInt64(_ value: Any?, field: String) throws -> UInt64 {
        guard let number = uint64(value), number > 0 else {
            throw ReleaseToolError.invalidInput("\(field) must be a positive integer")
        }
        return number
    }

    static func uint64(_ value: Any?) -> UInt64? {
        (value as? NSNumber)?.uint64Value
    }
}
