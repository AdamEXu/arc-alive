import Foundation
import ArcAliveUpdateCore

public enum ArcAliveReleaseToolCLI {
    public static func run(arguments: [String]) throws -> String {
        guard let domain = arguments.first else {
            throw ReleaseToolError.usage(usage())
        }
        let rest = Array(arguments.dropFirst())
        switch domain {
        case "keys":
            return try runKeys(arguments: rest)
        case "package":
            return try runPackage(arguments: rest)
        case "manifest":
            return try runManifest(arguments: rest)
        case "notes":
            return try runNotes(arguments: rest)
        case "publish":
            return try runPublish(arguments: rest)
        case "help", "--help", "-h":
            return usage() + "\n"
        default:
            throw ReleaseToolError.usage("unknown command \(domain)\n\(usage())")
        }
    }

    static func runKeys(arguments: [String]) throws -> String {
        guard let command = arguments.first else {
            throw ReleaseToolError.usage("usage: arc-alive-release keys generate|delegation ...")
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "generate":
            let options = try CLIParser.parse(
                rest,
                valueOptions: ["output", "repo-root"]
            )
            try CLIParser.requireNoPositional(options)
            let output = URL(fileURLWithPath: try options.required("output"))
            let result = try KeyCeremony.generate(
                outputDirectory: output,
                repositoryRoot: options.url("repo-root")
            )
            return try ReleaseJSON.outputObject([
                "ok": true,
                "root_key_files": result.rootKeyFiles,
                "release_key_file": result.releaseKeyFile,
                "root_key_ids": result.rootKeyIDs,
                "root_public_keys": result.rootPublicKeys,
                "release_key_id": result.releaseKeyID,
                "release_public_key": result.releasePublicKey,
                "trust_anchors_swift": result.trustAnchorsSwift,
                "private_file_mode": "600"
            ])
        case "delegation":
            let options = try CLIParser.parse(
                rest,
                valueOptions: ["root-key", "release-key", "version", "bump-from", "lifetime-months", "revoke", "issued", "output"]
            )
            try CLIParser.requireNoPositional(options)
            let releaseKeyPaths = options.allValues("release-key")
            guard !releaseKeyPaths.isEmpty else {
                throw ReleaseToolError.usage("missing required option --release-key")
            }
            let issued: Date
            if let text = options.value("issued") {
                guard let parsed = RFC3339.parse(text) else {
                    throw ReleaseToolError.invalidInput("--issued must be strict RFC 3339 UTC")
                }
                issued = parsed
            } else {
                issued = Date()
            }
            let result = try KeyCeremony.signDelegation(
                rootKeyFile: try options.requiredURL("root-key"),
                releaseKeyFiles: releaseKeyPaths.map { URL(fileURLWithPath: $0) },
                version: try options.uint64("version"),
                bumpFrom: options.url("bump-from"),
                lifetimeMonths: try options.int("lifetime-months") ?? 18,
                revokedKeyIDs: options.allValues("revoke"),
                issued: issued,
                outputFile: options.url("output")
            )
            return try ReleaseJSON.outputObject([
                "ok": true,
                "version": result.version,
                "issued": RFC3339.format(result.issued),
                "expires": RFC3339.format(result.expires),
                "release_key_ids": result.releaseKeyIDs,
                "revoked": result.revokedKeyIDs,
                "delegation": result.signedObject,
                "output": result.outputFile ?? NSNull()
            ])
        default:
            throw ReleaseToolError.usage("unknown keys command \(command)")
        }
    }

    static func runPackage(arguments: [String]) throws -> String {
        guard let command = arguments.first else {
            throw ReleaseToolError.usage("usage: arc-alive-release package engine|runtime ...")
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "engine":
            let options = try CLIParser.parse(
                rest,
                valueOptions: [
                    "framework", "output-dir", "serial", "name", "chromium", "arch", "min-macos", "runtime-min",
                    "shell-format", "arc-build", "same-profile-as", "cert-sha1", "asset-name", "metadata-output",
                    "check-engine-script", "arc-binary"
                ]
            )
            try CLIParser.requireNoPositional(options)
            guard !options.allValues("arc-binary").isEmpty, options.value("check-engine-script") != nil else {
                throw ReleaseToolError.usage("package engine requires --check-engine-script and at least one --arc-binary so check-engine.sh runs before publishing")
            }
            let shellFormats = try options.uint64List("shell-format").map(Int.init)
            let arcBuilds = try options.uint64List("arc-build")
            let package = try AssetPackager().packageEngine(EnginePackageOptions(
                framework: try options.requiredURL("framework"),
                outputDirectory: try options.requiredURL("output-dir"),
                serial: try options.requiredUInt64("serial"),
                name: try options.required("name"),
                chromium: try options.required("chromium"),
                architectures: options.stringList("arch").isEmpty ? [currentlyCompiledArchitecture()] : options.stringList("arch"),
                minimumMacOS: try options.required("min-macos"),
                runtimeMinimum: try options.requiredUInt64("runtime-min"),
                shellFormats: shellFormats.isEmpty ? [2] : shellFormats,
                arcBuilds: arcBuilds.isEmpty ? defaultArcBuilds : arcBuilds,
                sameProfileAs: try options.uint64List("same-profile-as"),
                certificateSHA1: try options.required("cert-sha1"),
                assetName: options.value("asset-name"),
                metadataOutput: options.url("metadata-output"),
                checkEngineScript: options.url("check-engine-script"),
                arcBinaries: options.allValues("arc-binary").map { URL(fileURLWithPath: $0) }
            ))
            return try packageOutput(package)
        case "runtime":
            let options = try CLIParser.parse(
                rest,
                valueOptions: [
                    "payload", "output-dir", "serial", "version", "shell-format", "cert-sha1", "root-public-key",
                    "check-script", "asset-name", "metadata-output"
                ]
            )
            try CLIParser.requireNoPositional(options)
            let shellFormats = try options.uint64List("shell-format").map(Int.init)
            let checkScript = options.url("check-script") ?? defaultCheckReleaseBinaryScript()
            guard let checkScript else {
                throw ReleaseToolError.usage("missing required option --check-script")
            }
            let rootKeys = options.allValues("root-public-key")
            let package = try AssetPackager().packageRuntime(RuntimePackageOptions(
                payload: try options.requiredURL("payload"),
                outputDirectory: try options.requiredURL("output-dir"),
                serial: try options.requiredUInt64("serial"),
                version: try options.required("version"),
                shellFormats: shellFormats.isEmpty ? [2] : shellFormats,
                certificateSHA1: try options.required("cert-sha1"),
                rootPublicKeys: rootKeys,
                checkReleaseBinaryScript: checkScript,
                assetName: options.value("asset-name"),
                metadataOutput: options.url("metadata-output")
            ))
            return try packageOutput(package)
        default:
            throw ReleaseToolError.usage("unknown package command \(command)")
        }
    }


    static func runManifest(arguments: [String]) throws -> String {
        guard let command = arguments.first else {
            throw ReleaseToolError.usage("usage: arc-alive-release manifest propose|sign|update|promote|hold ...")
        }
        let rest = Array(arguments.dropFirst())
        let options = try CLIParser.parse(rest, valueOptions: [
            "description", "payload", "existing", "delegation", "release-key", "root-public-key", "output", "payload-output",
            "serial", "issued", "expires", "rollout-percent", "hold", "channel"
        ], flagOptions: ["dry-run", "initial"])
        try CLIParser.requireNoPositional(options)
        let dryRun = options.flags.contains("dry-run")
        let initialRelease = options.flags.contains("initial")
        let rolloutPercent = try options.value("rollout-percent").map { try StrictValue.rolloutPercent(text: $0, field: "--rollout-percent") }
        switch command {
        case "propose":
            let result = try ManifestAuthoring.propose(ManifestProposeOptions(
                descriptionFile: try options.requiredURL("description"),
                existingEnvelope: options.url("existing"),
                serial: try optionalUInt64(options, "serial"),
                issued: try optionalDate(options, "issued") ?? Date(),
                expires: try optionalDate(options, "expires"),
                output: options.url("output"),
                dryRun: dryRun,
                initialRelease: initialRelease
            ))
            return try ReleaseJSON.outputObject([
                "ok": true, "output": result.output ?? NSNull(), "serial": result.serial,
                "channel": result.channel, "dry_run": result.dryRun
            ])
        case "sign":
            return try signOutput(ManifestAuthoring.sign(try manifestSignOptions(options, payload: try options.requiredURL("payload"), output: try options.requiredURL("output"), dryRun: dryRun)))
        case "update":
            let result = try ManifestAuthoring.update(
                descriptionFile: try options.requiredURL("description"),
                existingEnvelope: options.url("existing"),
                delegationFile: try options.requiredURL("delegation"),
                releaseKeyFile: try options.requiredURL("release-key"),
                rootPublicKeys: options.allValues("root-public-key"),
                output: try options.requiredURL("output"),
                payloadOutput: options.url("payload-output"),
                serial: try optionalUInt64(options, "serial"),
                expires: try optionalDate(options, "expires"),
                dryRun: dryRun,
                now: try optionalDate(options, "issued") ?? Date(),
                initialRelease: initialRelease
            )
            return try signOutput(result)
        case "promote", "hold":
            let result = try ManifestAuthoring.mutate(
                existingEnvelope: try options.requiredURL("existing"),
                delegationFile: try options.requiredURL("delegation"),
                releaseKeyFile: try options.requiredURL("release-key"),
                rootPublicKeys: options.allValues("root-public-key"),
                output: try options.requiredURL("output"),
                payloadOutput: options.url("payload-output"),
                rolloutPercent: command == "promote" ? (rolloutPercent ?? 100) : rolloutPercent,
                holdSerials: try options.uint64List("hold"),
                channel: options.value("channel"),
                serial: try optionalUInt64(options, "serial"),
                dryRun: dryRun
            )
            return try signOutput(result)
        default:
            throw ReleaseToolError.usage("unknown manifest command \(command)")
        }
    }

    static func manifestSignOptions(_ options: CLIOptions, payload: URL, output: URL, dryRun: Bool) throws -> ManifestSignOptions {
        ManifestSignOptions(
            payloadFile: payload,
            existingEnvelope: options.url("existing"),
            delegationFile: try options.requiredURL("delegation"),
            releaseKeyFile: try options.requiredURL("release-key"),
            rootPublicKeys: options.allValues("root-public-key"),
            output: output,
            payloadOutput: options.url("payload-output"),
            dryRun: dryRun,
            initialRelease: options.flags.contains("initial")
        )
    }

    static func signOutput(_ result: ManifestSignResult) throws -> String {
        try ReleaseJSON.outputObject([
            "ok": true,
            "envelope": result.envelopeFile ?? NSNull(),
            "payload": result.payloadFile ?? NSNull(),
            "serial": result.serial,
            "channel": result.channel,
            "release_id": result.releaseID,
            "signer_keyid": result.signerKeyID,
            "dry_run": result.dryRun,
            "client_equivalent_verification": true,
            "warnings": result.warnings,
            "rollout_percent": result.rolloutPercent,
            "rollout_applies_to_manual_checks": result.rolloutAppliesToManualChecks,
            "engine": result.engineSerial,
            "runtime": result.runtimeSerial,
            "holds": result.holds,
            "rollback": result.rollback ?? NSNull(),
            "delegation_version": result.delegationVersion,
            "expires": RFC3339.format(result.expires)
        ])
    }

    static func runNotes(arguments: [String]) throws -> String {
        guard arguments.first == "render" else {
            throw ReleaseToolError.usage("usage: arc-alive-release notes render --input FILE --release-id ID --output FILE [--dry-run]")
        }
        let options = try CLIParser.parse(Array(arguments.dropFirst()), valueOptions: ["input", "release-id", "output"], flagOptions: ["dry-run"])
        try CLIParser.requireNoPositional(options)
        let result = try PublishPlanning.renderNotes(
            input: try options.requiredURL("input"),
            output: try options.requiredURL("output"),
            releaseID: try options.required("release-id"),
            dryRun: options.flags.contains("dry-run")
        )
        return try PublishPlanning.output(result)
    }

    static func runPublish(arguments: [String]) throws -> String {
        guard let command = arguments.first else {
            throw ReleaseToolError.usage("usage: arc-alive-release publish plan|verify-envelope ...")
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "plan":
            let options = try CLIParser.parse(rest, valueOptions: ["envelope", "payload", "notes-html", "asset", "output-dir", "root-public-key"], flagOptions: ["dry-run"])
            try CLIParser.requireNoPositional(options)
            let assets = options.allValues("asset").map { URL(fileURLWithPath: $0) }
            let result = try PublishPlanning.plan(
                envelope: try options.requiredURL("envelope"),
                payload: options.url("payload"),
                notesHTML: try options.requiredURL("notes-html"),
                assets: assets,
                rootPublicKeys: options.allValues("root-public-key"),
                outputDirectory: options.url("output-dir"),
                dryRun: options.flags.contains("dry-run")
            )
            return try PublishPlanning.output(result)
        case "verify-envelope":
            let options = try CLIParser.parse(rest, valueOptions: ["envelope", "channel", "root-public-key", "at"])
            try CLIParser.requireNoPositional(options)
            let providedRoots = options.allValues("root-public-key")
            if providedRoots.isEmpty && TrustAnchors.production.isEmpty {
                throw ReleaseToolError.refusal("production trust anchors are empty in TrustAnchors.production; fill in the two root public keys before publishing signed manifests")
            }
            let envelopeURL = try options.requiredURL("envelope")
            let envelopeData = try Data(contentsOf: envelopeURL)
            let channel = try options.required("channel")
            let verified = try ManifestVerifier(rootKeys: RootKeyResolution.resolve(providedRoots)).verify(
                envelopeData: envelopeData,
                context: VerificationContext(now: try optionalDate(options, "at") ?? Date(), channel: channel)
            )
            let payloadObject = try ReleaseJSON.object(from: verified.payloadData, label: "verified manifest payload")
            return try ReleaseJSON.outputObject([
                "ok": true,
                "channel": verified.manifest.channel,
                "serial": verified.manifest.serial,
                "release_id": verified.manifest.release.id,
                "signer_keyid": verified.signerKeyID,
                "payload": payloadObject,
                "delegation": [
                    "version": verified.delegation.version,
                    "issued": RFC3339.format(verified.delegation.issued),
                    "expires": RFC3339.format(verified.delegation.expires),
                    "release_key_ids": verified.delegation.releaseKeys.map(\.keyID),
                    "revoked": verified.delegation.revokedKeyIDs.sorted()
                ]
            ])
        default:
            throw ReleaseToolError.usage("unknown publish command \(command)")
        }
    }

    static func optionalUInt64(_ options: CLIOptions, _ name: String) throws -> UInt64? {
        guard let value = options.value(name) else { return nil }
        guard let number = UInt64(value) else { throw ReleaseToolError.invalidInput("invalid integer for --\(name): \(value)") }
        return number
    }

    static func optionalDate(_ options: CLIOptions, _ name: String) throws -> Date? {
        guard let value = options.value(name) else { return nil }
        guard let date = RFC3339.parse(value) else { throw ReleaseToolError.invalidInput("invalid RFC 3339 UTC date for --\(name): \(value)") }
        return date
    }

    static func packageOutput(_ package: PackageResult) throws -> String {
        try ReleaseJSON.outputObject([
            "ok": true,
            "zip": package.zipFile,
            "metadata": package.metadataFile,
            "size": package.size,
            "sha256": package.sha256,
            "unpacked_size": package.unpackedSize,
            "tree_sha256": package.treeSHA256,
            "cert_sha1": package.certificateSHA1,
            "checks": package.checks
        ])
    }

    static func defaultCheckReleaseBinaryScript() -> URL? {
        var current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true).standardizedFileURL
        while true {
            let fromRepo = current.appendingPathComponent("updater/scripts/check-release-binary.sh")
            if FileManager.default.isExecutableFile(atPath: fromRepo.path) { return fromRepo }
            let fromUpdater = current.appendingPathComponent("scripts/check-release-binary.sh")
            if FileManager.default.isExecutableFile(atPath: fromUpdater.path) { return fromUpdater }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
    }

    static func currentlyCompiledArchitecture() -> String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    static let defaultArcBuilds: [UInt64] = [89123, 89666, 90280, 90370, 90755, 90936, 91305, 91404, 91442, 91540, 91669, 92241, 93916]

    static func usage() -> String {
        """
        usage: arc-alive-release <command> [options]
          keys generate --output DIR
          keys delegation --root-key FILE --release-key FILE (--version 1 | --bump-from FILE) [--lifetime-months 18] [--revoke KEYID] [--output FILE]
          package engine --framework DIR --output-dir DIR --serial N --name NAME --chromium V --min-macos V --runtime-min N --cert-sha1 HEX --check-engine-script FILE --arc-binary FILE [options]
          package runtime --payload DIR --output-dir DIR --serial N --version V --cert-sha1 HEX --root-public-key B64 --root-public-key B64 [options]
          manifest propose --description FILE (--existing FILE | --initial) [--serial N] [--output FILE] [--dry-run]
          manifest sign --payload FILE --delegation FILE --release-key FILE --root-public-key B64 --root-public-key B64 --output FILE (--existing FILE | --initial) [--dry-run]
          manifest update --description FILE --delegation FILE --release-key FILE --root-public-key B64 --root-public-key B64 --output FILE (--existing FILE | --initial) [--dry-run]
          manifest promote|hold --existing FILE --delegation FILE --release-key FILE --root-public-key B64 --root-public-key B64 --output FILE [--rollout-percent N] [--hold SERIAL] [--dry-run]
          notes render --input FILE --release-id ID --output FILE [--dry-run]
          publish plan --envelope FILE --notes-html FILE --asset ZIP [--asset ZIP] --root-public-key B64 --root-public-key B64 [--output-dir REPO] [--dry-run]
          publish verify-envelope --envelope FILE --channel CHANNEL [--root-public-key B64] [--at RFC3339]
        """
    }
}
