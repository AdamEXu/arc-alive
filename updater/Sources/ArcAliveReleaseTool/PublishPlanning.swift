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
        let html = try ReleaseNotesRendering.htmlFragment(from: input)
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
        let html = try ReleaseNotesRendering.htmlFragment(from: notesHTML)
        let htmlData = Data(html.utf8)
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

public enum ReleaseNotesRendering {
    public static func htmlFragment(from input: URL) throws -> String {
        let source = String(decoding: try Data(contentsOf: input), as: UTF8.self)
        let html: String
        if input.pathExtension.lowercased() == "md" || input.pathExtension.lowercased() == "markdown" {
            html = try renderMarkdown(source)
        } else {
            html = source
        }
        _ = try ReleaseNotesHTML(validating: html)
        return html
    }

    static func renderMarkdown(_ markdown: String) throws -> String {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var blocks: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                index += 1
                continue
            }
            if let level = headingLevel(line) {
                let text = String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                blocks.append("<h\(level)>\(try renderInline(text))</h\(level)>")
                index += 1
                continue
            }
            if unorderedItem(line) != nil {
                var items: [String] = []
                while index < lines.count, let item = unorderedItem(lines[index].trimmingCharacters(in: .whitespaces)) {
                    items.append("<li>\(try renderInline(item))</li>")
                    index += 1
                }
                blocks.append("<ul>" + items.joined() + "</ul>")
                continue
            }
            if orderedItem(line) != nil {
                var items: [String] = []
                while index < lines.count, let item = orderedItem(lines[index].trimmingCharacters(in: .whitespaces)) {
                    items.append("<li>\(try renderInline(item))</li>")
                    index += 1
                }
                blocks.append("<ol>" + items.joined() + "</ol>")
                continue
            }
            var paragraph: [String] = []
            while index < lines.count {
                let part = lines[index].trimmingCharacters(in: .whitespaces)
                if part.isEmpty || headingLevel(part) != nil || unorderedItem(part) != nil || orderedItem(part) != nil { break }
                paragraph.append(part)
                index += 1
            }
            blocks.append("<p>\(try renderInline(paragraph.joined(separator: " ")))</p>")
        }
        return blocks.joined(separator: "\n")
    }

    static func headingLevel(_ line: String) -> Int? {
        var count = 0
        for character in line {
            if character == "#" { count += 1 } else { break }
        }
        guard (1...6).contains(count), line.count > count, line[line.index(line.startIndex, offsetBy: count)] == " " else { return nil }
        return count
    }

    static func unorderedItem(_ line: String) -> String? {
        guard line.hasPrefix("- ") || line.hasPrefix("* ") else { return nil }
        return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    static func orderedItem(_ line: String) -> String? {
        guard let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty else { return nil }
        let rest = line[line.index(after: dot)...]
        guard rest.hasPrefix(" ") else { return nil }
        return rest.trimmingCharacters(in: .whitespaces)
    }

    static func renderInline(_ input: String) throws -> String {
        var text = input
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        text = try replace(pattern: "`([^`]+)`", in: text) { first, _ in "<code>\(first)</code>" }
        text = try replace(pattern: "\\[([^\\]]+)\\]\\((https://[^\\s)]+)\\)", in: text) { text, target in
            let decodedTarget = target.replacingOccurrences(of: "&amp;", with: "&")
            guard URLComponents(string: decodedTarget)?.scheme == "https", URLComponents(string: decodedTarget)?.host?.isEmpty == false else {
                throw ReleaseToolError.invalidInput("markdown link target must be HTTPS: \(decodedTarget)")
            }
            return "<a href=\"\(target)\">\(text)</a>"
        }
        text = try replace(pattern: "\\*\\*([^*]+)\\*\\*", in: text) { first, _ in "<strong>\(first)</strong>" }
        text = try replace(pattern: "\\*([^*]+)\\*", in: text) { first, _ in "<em>\(first)</em>" }
        return text
    }

    static func replace(pattern: String, in input: String, transform: (String, String) throws -> String) throws -> String {
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        var result = input
        for match in regex.matches(in: input, range: range).reversed() {
            guard let matchRange = Range(match.range, in: result),
                  let firstRange = Range(match.range(at: 1), in: result) else { continue }
            let first = String(result[firstRange])
            var second = ""
            if match.numberOfRanges > 2, let secondRange = Range(match.range(at: 2), in: result) {
                second = String(result[secondRange])
            }
            result.replaceSubrange(matchRange, with: try transform(first, second))
        }
        return result
    }
}
