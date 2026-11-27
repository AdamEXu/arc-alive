import CryptoKit
import Foundation
import Testing
@testable import ArcAliveUpdateCore

@Suite struct TreeHashTests {
    @Test
    func testControlledTreeMatchesShellImplementation() throws {
        let root = try makeControlledTree()
        defer { try? FileManager.default.removeItem(at: root) }

        let swiftHash = try FrameworkTreeHash.hash(rootAt: root)
        let shellHash = try shellTreeHash(at: root)
        expectEqual(swiftHash, shellHash)
    }

    @Test
    func testSampleArcCoreFrameworkMatchesShellImplementation() throws {
        guard let samplePath = ProcessInfo.processInfo.environment["ARC_ALIVE_SAMPLE_ARCCORE"] else {
            return
        }
        let root = URL(fileURLWithPath: samplePath)
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw TestSupportError.missingValue("ARC_ALIVE_SAMPLE_ARCCORE does not exist")
        }

        let swiftHash = try FrameworkTreeHash.hash(rootAt: root)
        let shellHash = try shellTreeHash(at: root)
        expectEqual(swiftHash, shellHash)
        expectEqual(swiftHash.count, 64)
    }

    @Test
    func testPureDigestUsesLinksBeforeFilesAndExactLineFormat() throws {
        let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let entries: [TreeHashEntry] = [
            .file(path: Data("./z".utf8), sha256: Data(hex: emptyHash)),
            .symbolicLink(path: Data("./a".utf8), target: Data("target".utf8))
        ]
        let digest = FrameworkTreeHash.digest(entries: entries)
        let expectedInput = "link ./a -> target\n\(emptyHash)  ./z\n"
        expectEqual(digest, sha256Hex(StringData: expectedInput))
    }

    private func makeControlledTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("arc-alive-treehash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Versions/A/Resources", isDirectory: true),
            withIntermediateDirectories: true
        )
        try "alpha".write(to: root.appendingPathComponent("Versions/A/Resources/a.txt"), atomically: true, encoding: .utf8)
        try "beta\n".write(to: root.appendingPathComponent("Versions/A/Resources/B.txt"), atomically: true, encoding: .utf8)
        try "unicode".write(to: root.appendingPathComponent("Versions/A/Resources/é.txt"), atomically: true, encoding: .utf8)
        try "newline".write(to: root.appendingPathComponent("Versions/A/Resources/with\nnewline.txt"), atomically: true, encoding: .utf8)
        try "backslash".write(to: root.appendingPathComponent("Versions/A/Resources/back\\slash.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Current"),
            withDestinationURL: URL(fileURLWithPath: "A", relativeTo: root.appendingPathComponent("Versions"))
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Resources"),
            withDestinationURL: URL(fileURLWithPath: "Versions/Current/Resources", relativeTo: root)
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("TrailingNewlineLink"),
            withDestinationURL: URL(fileURLWithPath: "target\n", relativeTo: root)
        )
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a/b", isDirectory: true), withIntermediateDirectories: true)
        try "nested".write(to: root.appendingPathComponent("a/b/c"), atomically: true, encoding: .utf8)
        try "dot".write(to: root.appendingPathComponent("a.b"), atomically: true, encoding: .utf8)
        try Data().write(to: root.appendingPathComponent("-empty"))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("a/link\nwith\\odd").path,
            withDestinationPath: "../a.b"
        )
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("a/b/dirlink").path,
            withDestinationPath: ".."
        )
        expectEqual(mkfifo(root.appendingPathComponent("a/fifo").path, 0o600), 0)
        return root
    }

    private func shellTreeHash(at url: URL) throws -> String {
        let command = """
        cd \(shellQuote(url.path)) && { \
        find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done; \
        find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; \
        } | shasum -a 256 | awk '{print $1}'
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        expectEqual(process.terminationStatus, 0, error)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shellQuote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func sha256Hex(StringData string: String) -> String {
        var copy = string
        return copy.withUTF8 { buffer in
            var sha = SHA256()
            sha.update(bufferPointer: UnsafeRawBufferPointer(buffer))
            return Hex.encode(sha.finalize())
        }
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
