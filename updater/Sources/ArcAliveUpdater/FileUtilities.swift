import CryptoKit
import Foundation
import Darwin

public enum FileUtilities {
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

    public static func fileSize(at url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    public static func directorySize(at url: URL) throws -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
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

    public static func volumeAvailableCapacity(at url: URL) -> UInt64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage, capacity > 0 {
            return UInt64(max(0, capacity))
        }
        if let capacity = values?.volumeAvailableCapacity, capacity > 0 {
            return UInt64(max(0, capacity))
        }
        var status = statvfs()
        guard statvfs(url.path, &status) == 0 else { return 0 }
        return UInt64(status.f_bavail) * UInt64(status.f_frsize)
    }

    public static func removeItemIfExists(at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public static func replaceSymlink(at url: URL, target: String) throws {
        try removeItemIfExists(at: url)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    public static func isMachO(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count >= 4 else { return false }
        let magic = data.prefix(4)
        return magic == Data([0xfe, 0xed, 0xfa, 0xcf]) ||
            magic == Data([0xcf, 0xfa, 0xed, 0xfe]) ||
            magic == Data([0xca, 0xfe, 0xba, 0xbe])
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
}

public struct ProcessResult: Equatable, Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
}

public enum ProcessRunner {
    public static func run(_ executable: URL, arguments: [String], environment: [String: String]? = nil) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        let temporaryBase = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let temporary = temporaryBase.appendingPathComponent("arc-alive-process-\(UUID().uuidString)", isDirectory: true)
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
        try process.run()
        process.waitUntilExit()
        try? stdout.close()
        try? stderr.close()
        let outData = try Data(contentsOf: stdoutURL)
        let errData = try Data(contentsOf: stderrURL)
        return ProcessResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    public static func requireSuccess(_ executable: URL, arguments: [String], environment: [String: String]? = nil) throws -> ProcessResult {
        let result = try run(executable, arguments: arguments, environment: environment)
        guard result.status == 0 else {
            throw UpdaterError.processFailed(path: executable.path, status: result.status, stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }
}

public struct UpdateLogger: Sendable {
    public let file: URL
    private let queue = DispatchQueue(label: "arc-alive-update-log")

    public init(file: URL) {
        self.file = file
    }

    public static func defaultFile() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Arc Alive/update.log")
    }

    public func log(_ event: String, transaction: String? = nil, details: [String: String] = [:]) {
        queue.sync {
            do {
                try rotateIfNeeded()
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                var fields = [iso(Date()), event]
                if let transaction { fields.append("txn=\(transaction)") }
                for key in details.keys.sorted() {
                    fields.append("\(key)=\(details[key] ?? "")")
                }
                let line = fields.joined(separator: " ") + "\n"
                if FileManager.default.fileExists(atPath: file.path) {
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data(line.utf8))
                    try handle.close()
                } else {
                    try Data(line.utf8).write(to: file, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
            } catch {
            }
        }
    }

    private func rotateIfNeeded() throws {
        guard FileManager.default.fileExists(atPath: file.path),
              (try? FileUtilities.fileSize(at: file)) ?? 0 >= 1_000_000 else { return }
        let second = file.appendingPathExtension("2")
        let first = file.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: second)
        if FileManager.default.fileExists(atPath: first.path) {
            try? FileManager.default.moveItem(at: first, to: second)
        }
        try FileManager.default.moveItem(at: file, to: first)
    }

    private func iso(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }
}
