import Foundation
import ArcAliveUpdateCore

public struct PublishPlanResult {
    public let releaseID: String
    public let channel: String
    public let githubAssets: [String]
    public let pagesFiles: [String]
    public let outputDirectory: String?
    public let dryRun: Bool
    public var assumedPublishedURLs: [String] = []
}

public enum PublishPlanning {
    public static func renderNotes(input: URL, output: URL, releaseID: String, dryRun: Bool) throws -> PublishPlanResult {
        try validateReleaseID(releaseID)
        let fragment = try ReleaseNotesRendering.htmlFragment(from: input)
        let html = ReleaseNotesRendering.pageDocument(fragment: fragment, releaseID: releaseID)
        if !dryRun {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ReleaseFileUtilities.atomicWrite(Data(html.utf8), to: output)
        }
        return PublishPlanResult(releaseID: releaseID, channel: "", githubAssets: [], pagesFiles: [output.path], outputDirectory: dryRun ? nil : output.deletingLastPathComponent().path, dryRun: dryRun)
    }

    public static func plan(envelope: URL, payload: URL?, notesHTML: URL, assets: [URL], rootPublicKeys: [String] = [], outputDirectory: URL?, dryRun: Bool, now: Date = Date()) throws -> PublishPlanResult {
        let envelopeData = try Data(contentsOf: envelope)
        let envelopeObject = try ReleaseJSON.object(from: envelopeData, label: "signed manifest envelope")
        guard let payloadText = envelopeObject["payload"] as? String,
              let payloadData = Data(base64Encoded: payloadText) else {
            throw ReleaseToolError.invalidInput("envelope has no valid payload")
        }
        let payloadObject = try ReleaseJSON.object(from: payloadData, label: "signed manifest payload")
        guard let channel = payloadObject["channel"] as? String else {
            throw ReleaseToolError.invalidInput("signed payload is missing channel")
        }
        let verified = try ManifestVerifier(rootKeys: RootKeyResolution.resolve(rootPublicKeys)).verify(
            envelopeData: envelopeData,
            context: VerificationContext(now: now, channel: channel)
        )
        let releaseID = verified.manifest.release.id
        try validateReleaseID(releaseID)
        let html = try ReleaseNotesRendering.fragmentFromNotesFile(notesHTML)
        guard html == verified.manifest.release.notesHTML?.html else {
            throw ReleaseToolError.refusal("release notes in \(notesHTML.path) differ from release.notes_html in the signed manifest")
        }
        let htmlData = Data(ReleaseNotesRendering.pageDocument(fragment: html, releaseID: releaseID).utf8)
        let readablePayload = try payload.map { try Data(contentsOf: $0) } ?? payloadData
        guard readablePayload == payloadData else {
            throw ReleaseToolError.refusal("readable payload does not match the signed envelope payload")
        }
        let described = verified.manifest.engines.map(\.asset) + verified.manifest.runtimes.map(\.asset)
        let assetNames = try assets.map { url -> String in
            let name = url.lastPathComponent
            guard FileManager.default.fileExists(atPath: url.path) else { throw ReleaseToolError.missingFile(url.path) }
            let sha256 = try ReleaseFileUtilities.sha256File(at: url)
            let size = try ReleaseFileUtilities.fileSize(at: url)
            guard let match = described.first(where: { $0.sha256 == sha256 }) else {
                throw ReleaseToolError.refusal("release asset \(name) does not match any asset SHA-256 in the signed manifest")
            }
            guard match.size == size else {
                throw ReleaseToolError.refusal("release asset \(name) size \(size) differs from the signed size \(match.size)")
            }
            guard match.urls.contains(where: { URL(string: $0)?.lastPathComponent == name }) else {
                throw ReleaseToolError.refusal("release asset \(name) is not the file name used by its signed download URLs \(match.urls.joined(separator: ", "))")
            }
            return name
        }
        let target = [
            verified.manifest.engine(serial: verified.manifest.release.engineSerial)?.asset,
            verified.manifest.runtime(serial: verified.manifest.release.runtimeSerial)?.asset
        ].compactMap { $0 }
        let given = Set(try assets.map { try ReleaseFileUtilities.sha256File(at: $0) })
        let alreadyPublished = target.filter { !given.contains($0.sha256) }.flatMap(\.urls)
        let manifestPath = "docs/update/v1/\(channel).json"
        let payloadPath = "docs/update/v1/\(channel).payload.json"
        let notesPath = "docs/release-notes/\(releaseID).html"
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
            dryRun: dryRun,
            assumedPublishedURLs: alreadyPublished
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
            "target_assets_not_given_must_already_exist": result.assumedPublishedURLs,
            "push_performed": false
        ])
    }

    static func validateReleaseID(_ value: String) throws {
        try ManifestAuthoring.validateReleaseID(value)
    }
}

public enum ReleaseNotesRendering {
    public static func pageDocument(fragment: String, releaseID: String) -> String {
        "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<title>Arc Alive \(releaseID)</title>\n</head>\n<body>\n\(fragment)\n</body>\n</html>\n"
    }

    public static func fragmentFromNotesFile(_ input: URL) throws -> String {
        let source = String(decoding: try Data(contentsOf: input), as: UTF8.self)
        guard source.hasPrefix("<!doctype html>") else {
            return try htmlFragment(from: input)
        }
        guard let bodyStart = source.range(of: "<body>\n"),
              let bodyEnd = source.range(of: "\n</body>") else {
            throw ReleaseToolError.invalidInput("rendered release notes page is missing its body")
        }
        let fragment = String(source[bodyStart.upperBound..<bodyEnd.lowerBound])
        _ = try ReleaseNotesHTML(validating: fragment)
        return fragment
    }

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
        guard !input.unicodeScalars.contains(where: { $0 == placeholderOpen || $0 == placeholderClose }) else {
            throw ReleaseToolError.invalidInput("release notes must not contain private-use characters U+E000 or U+E001")
        }
        var protected: [String] = []
        func protect(_ html: String) -> String {
            protected.append(html)
            return "\(Character(placeholderOpen))\(protected.count - 1)\(Character(placeholderClose))"
        }
        var text = input
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        text = try replace(pattern: "`([^`]+)`", in: text) { first, _ in protect("<code>\(first)</code>") }
        text = try replace(pattern: "\\[([^\\]]+)\\]\\((https://[^\\s)]+)\\)", in: text) { label, target in
            let decodedTarget = target.replacingOccurrences(of: "&amp;", with: "&")
            guard let components = URLComponents(string: decodedTarget), components.scheme == "https", components.host?.isEmpty == false else {
                throw ReleaseToolError.invalidInput("markdown link target must be HTTPS: \(decodedTarget)")
            }
            return protect("<a href=\"\(target)\">\(try renderEmphasis(label))</a>")
        }
        text = try renderEmphasis(text)
        for (index, html) in protected.enumerated().reversed() {
            text = text.replacingOccurrences(of: "\(Character(placeholderOpen))\(index)\(Character(placeholderClose))", with: html)
        }
        return text
    }

    private static let placeholderOpen = Unicode.Scalar(0xE000)!
    private static let placeholderClose = Unicode.Scalar(0xE001)!

    static func renderEmphasis(_ input: String) throws -> String {
        var text = try replace(pattern: "\\*\\*([^*]+)\\*\\*", in: input) { first, _ in "<strong>\(first)</strong>" }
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
