import CryptoKit
import Foundation
import ArcAliveUpdateCore

public struct ReleaseProcessResult: Equatable, Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
}

public enum ReleaseProcessRunner {
    public static func run(
        _ executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Data? = nil
    ) throws -> ReleaseProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        if let environment {
            process.environment = environment
        }
        let temporaryBase = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let temporary = temporaryBase.appendingPathComponent("arc-alive-release-process-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stdoutURL = temporary.appendingPathComponent("stdout")
        let stderrURL = temporary.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        process.standardOutput = stdout
        process.standardError = stderr
        var inputPipe: Pipe?
        if let standardInput {
            let pipe = Pipe()
            process.standardInput = pipe
            inputPipe = pipe
            _ = standardInput
        }
        try process.run()
        if let standardInput, let inputPipe {
            inputPipe.fileHandleForWriting.write(standardInput)
            try? inputPipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        try? stdout.close()
        try? stderr.close()
        let outData = try Data(contentsOf: stdoutURL)
        let errData = try Data(contentsOf: stderrURL)
        return ReleaseProcessResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    public static func requireSuccess(
        _ executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Data? = nil
    ) throws -> ReleaseProcessResult {
        let result = try run(executable, arguments: arguments, currentDirectory: currentDirectory, environment: environment, standardInput: standardInput)
        guard result.status == 0 else {
            throw ReleaseToolError.processFailed(
                path: executable.path,
                status: result.status,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result
    }
}

public enum ReleaseFileUtilities {
    public static func sha256File(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            data.withUnsafeBytes { bytes in
                sha.update(bufferPointer: bytes)
            }
        }
        return Data(sha.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha1File(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return Data(Insecure.SHA1.hash(data: data)).map { String(format: "%02x", $0) }.joined()
    }

    public static func fileSize(at url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    public static func directorySize(at url: URL) throws -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values.isRegularFile == true {
                total += UInt64(values.fileSize ?? 0)
            }
        }
        return total
    }

    public static func atomicWrite(_ data: Data, to url: URL, mode: Int = 0o644) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    public static func writePrivateNewFile(_ data: Data, to url: URL, overwrite: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if overwrite, FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let flags = O_WRONLY | O_CREAT | O_EXCL
        let descriptor = open(url.path, flags, 0o600)
        guard descriptor >= 0 else {
            throw ReleaseToolError.refusal("private key file already exists or cannot be created: \(url.path)")
        }
        defer { close(descriptor) }
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = write(descriptor, baseAddress.advanced(by: written), data.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += count
            }
        }
    }

    public static func regularFiles(under url: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return [] }
        var files: [URL] = []
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                files.append(item)
            }
        }
        return files
    }

    public static func isMachO(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count >= 4 else { return false }
        let magic = data.prefix(4)
        return magic == Data([0xfe, 0xed, 0xfa, 0xce]) ||
            magic == Data([0xce, 0xfa, 0xed, 0xfe]) ||
            magic == Data([0xfe, 0xed, 0xfa, 0xcf]) ||
            magic == Data([0xcf, 0xfa, 0xed, 0xfe]) ||
            magic == Data([0xca, 0xfe, 0xba, 0xbe]) ||
            magic == Data([0xbe, 0xba, 0xfe, 0xca]) ||
            magic == Data([0xca, 0xfe, 0xba, 0xbf]) ||
            magic == Data([0xbf, 0xba, 0xfe, 0xca])
    }
}

public enum ReleaseJSON {
    public static func canonicalData(_ object: [String: Any]) throws -> Data {
        try CanonicalJSON.encode(object)
    }

    public static func canonicalString(_ object: [String: Any]) throws -> String {
        String(decoding: try canonicalData(object), as: UTF8.self)
    }

    public static func object(from data: Data, label: String) throws -> [String: Any] {
        let value = try JSONSerialization.jsonObject(with: data)
        guard let object = value as? [String: Any] else {
            throw ReleaseToolError.invalidInput("\(label) must be a JSON object")
        }
        return object
    }

    public static func object(at url: URL, label: String) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ReleaseToolError.missingFile(url.path)
        }
        return try object(from: Data(contentsOf: url), label: label)
    }

    public static func outputObject(_ fields: [String: Any]) throws -> String {
        try canonicalString(fields) + "\n"
    }
}
