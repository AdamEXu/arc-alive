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
        case "package", "manifest", "notes", "publish":
            throw ReleaseToolError.usage("\(domain) is not implemented yet\n\(usage())")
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
                valueOptions: ["output", "repo-root"],
                flagOptions: ["force"]
            )
            try CLIParser.requireNoPositional(options)
            let output = URL(fileURLWithPath: try options.required("output"))
            let result = try KeyCeremony.generate(
                outputDirectory: output,
                repositoryRoot: options.url("repo-root"),
                overwrite: options.flags.contains("force")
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

    static func usage() -> String {
        """
        usage: arc-alive-release <command> [options]
          keys generate --output DIR [--force]
          keys delegation --root-key FILE --release-key FILE [--version N | --bump-from FILE] [--lifetime-months 18] [--revoke KEYID] [--output FILE]
          package engine ...
          package runtime ...
          manifest propose|sign|update|promote|hold ...
          notes render ...
          publish plan ...
        """
    }
}
