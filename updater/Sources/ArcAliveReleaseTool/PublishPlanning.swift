import Foundation
import ArcAliveUpdateCore

public struct PublishPlanResult {
    public let releaseID: String
    public let channel: String
    public let githubAssets: [String]
    public let pagesFiles: [String]
    public let outputDirectory: String?
    public let dryRun: Bool
}

public enum PublishPlanning {
    public static func renderNotes(input: URL, output: URL, releaseID: String, dryRun: Bool) throws -> PublishPlanResult {
        try validateReleaseID(releaseID)
        let html = String(decoding: try Data(contentsOf: input), as: UTF8.self)
        _ = try ReleaseNotesHTML(validating: html)
        if !dryRun {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ReleaseFileUtilities.atomicWrite(Data(html.utf8), to: output)
        }
        return PublishPlanResult(releaseID: releaseID, channel: "", githubAssets: [], pagesFiles: [output.path], outputDirectory: dryRun ? nil : output.deletingLastPathComponent().path, dryRun: dryRun)
    }

    public static func plan(envelope: URL, payload: URL?, notesHTML: URL, assets: [URL], outputDirectory: URL?, dryRun: Bool) throws -> PublishPlanResult {
        let envelopeData = try Data(contentsOf: envelope)
        let envelopeObject = try ReleaseJSON.object(from: envelopeData, label: "signed manifest envelope")
        guard let payloadText = envelopeObject["payload"] as? String,
              let payloadData = Data(base64Encoded: payloadText) else {
            throw ReleaseToolError.invalidInput("envelope has no valid payload")
        }
        let payloadObject = try ReleaseJSON.object(from: payloadData, label: "signed manifest payload")
        guard let channel = payloadObject["channel"] as? String,
              let release = payloadObject["release"] as? [String: Any],
              let releaseID = release["id"] as? String else {
            throw ReleaseToolError.invalidInput("signed payload is missing channel or release.id")
        }
        try validateReleaseID(releaseID)
        let htmlData = try Data(contentsOf: notesHTML)
        let html = String(decoding: htmlData, as: UTF8.self)
        _ = try ReleaseNotesHTML(validating: html)
        let readablePayload = try payload.map { try Data(contentsOf: $0) } ?? payloadData
        guard readablePayload == payloadData else {
            throw ReleaseToolError.refusal("readable payload does not match the signed envelope payload")
        }
        let manifestPath = "update/v1/\(channel).json"
        let payloadPath = "update/v1/\(channel).payload.json"
        let notesPath = "release-notes/\(releaseID).html"
        let assetNames = try assets.map { url -> String in
            let name = url.lastPathComponent
            guard name.hasSuffix(".zip") else { throw ReleaseToolError.invalidInput("release asset \(name) must be a zip") }
            guard FileManager.default.fileExists(atPath: url.path) else { throw ReleaseToolError.missingFile(url.path) }
            return name
        }
        if let outputDirectory, !dryRun {
            let manifestOut = outputDirectory.appendingPathComponent(manifestPath)
            let payloadOut = outputDirectory.appendingPathComponent(payloadPath)
            let notesOut = outputDirectory.appendingPathComponent(notesPath)
            for file in [manifestOut, payloadOut, notesOut] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try ReleaseFileUtilities.atomicWrite(envelopeData, to: manifestOut)
            try ReleaseFileUtilities.atomicWrite(payloadData, to: payloadOut)
            try ReleaseFileUtilities.atomicWrite(htmlData, to: notesOut)
        }
        return PublishPlanResult(
            releaseID: releaseID,
            channel: channel,
            githubAssets: assetNames,
            pagesFiles: [manifestPath, payloadPath, notesPath],
            outputDirectory: dryRun ? nil : outputDirectory?.path,
            dryRun: dryRun
        )
    }

    public static func output(_ result: PublishPlanResult) throws -> String {
        try ReleaseJSON.outputObject([
            "ok": true,
            "release_id": result.releaseID,
            "channel": result.channel,
            "github_assets": result.githubAssets,
            "pages_files": result.pagesFiles,
            "output_directory": result.outputDirectory ?? NSNull(),
            "dry_run": result.dryRun,
            "push_performed": false
        ])
    }

    static func validateReleaseID(_ value: String) throws {
        try ManifestAuthoring.validateReleaseID(value)
    }
}
