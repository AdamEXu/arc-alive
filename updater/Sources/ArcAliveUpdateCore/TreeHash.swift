import CryptoKit
import Foundation

public enum TreeHashError: Error, Equatable, CustomStringConvertible {
    case notDirectory(String)
    case posixError(path: String, operation: String, errno: Int32)

    public var description: String {
        switch self {
        case .notDirectory(let path): "not a directory: \(path)"
        case .posixError(let path, let operation, let errno): "\(operation) failed for \(path) with errno \(errno)"
        }
    }
}

public enum TreeHashEntry: Equatable, Sendable {
    case file(path: Data, sha256: Data)
    case symbolicLink(path: Data, target: Data)

    var path: Data {
        switch self {
        case .file(let path, _): path
        case .symbolicLink(let path, _): path
        }
    }
}

public enum FrameworkTreeHash {
    public static func hash(rootAt url: URL) throws -> String {
        try hash(rootAtPath: url.path)
    }

    public static func hash(rootAtPath path: String) throws -> String {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw TreeHashError.notDirectory(path)
        }
        let entries = try scan(rootAtPath: path)
        return digest(entries: entries)
    }

    public static func digest(entries: [TreeHashEntry]) -> String {
        let links = entries.compactMap { entry -> (path: Data, target: Data)? in
            guard case .symbolicLink(let path, let target) = entry else { return nil }
            return (path, target)
        }.sorted { lexicographicallyPrecedes(Array($0.path), Array($1.path)) }
        let files = entries.compactMap { entry -> (path: Data, sha256: Data)? in
            guard case .file(let path, let sha256) = entry else { return nil }
            return (path, sha256)
        }.sorted { lexicographicallyPrecedes(Array($0.path), Array($1.path)) }

        var sha = SHA256()
        for link in links {
            update(&sha, bytes: Array("link ".utf8))
            update(&sha, bytes: Array(link.path))
            update(&sha, bytes: Array(" -> ".utf8))
            // Command substitution in the shell pipeline strips trailing LF bytes from readlink output.
            var target = Array(link.target)
            while target.last == 10 {
                target.removeLast()
            }
            update(&sha, bytes: target)
            update(&sha, bytes: [10])
        }
        for file in files {
            let escapedPath = escapeFilePathForShasum(Array(file.path))
            if escapedPath.escaped {
                update(&sha, bytes: [92])
            }
            update(&sha, bytes: Array(Hex.encode(file.sha256).utf8))
            update(&sha, bytes: [32, 32])
            update(&sha, bytes: escapedPath.bytes)
            update(&sha, bytes: [10])
        }
        return Hex.encode(sha.finalize())
    }

    private static func scan(rootAtPath path: String) throws -> [TreeHashEntry] {
        let rootBytes = Array(path.utf8)
        return try scanDirectory(rootBytes: rootBytes, relativeBytes: [])
    }

    private static func scanDirectory(rootBytes: [UInt8], relativeBytes: [UInt8]) throws -> [TreeHashEntry] {
        let absoluteBytes = joinBytes(rootBytes, relativeBytes)
        let directory: UnsafeMutablePointer<DIR>? = withCPath(absoluteBytes) { opendir($0) }
        guard let directory else {
            let number = errno
            throw TreeHashError.posixError(
                path: String(decoding: absoluteBytes, as: UTF8.self),
                operation: "opendir",
                errno: number
            )
        }
        defer { closedir(directory) }

        var entries: [TreeHashEntry] = []
        while let item = readdir(directory) {
            var rawName = item.pointee.d_name
            let nameBytes = withUnsafeBytes(of: &rawName) { bytes in
                let end = bytes.firstIndex(of: 0) ?? bytes.count
                return Array(bytes[..<end])
            }
            if nameBytes == [46] || nameBytes == [46, 46] { continue }

            let childRelative = relativeBytes.isEmpty ? nameBytes : relativeBytes + [47] + nameBytes
            let childAbsolute = joinBytes(rootBytes, childRelative)
            var status = stat()
            let statResult = withCPath(childAbsolute) { lstat($0, &status) }
            guard statResult == 0 else {
                let number = errno
                throw TreeHashError.posixError(
                    path: String(decoding: childAbsolute, as: UTF8.self),
                    operation: "lstat",
                    errno: number
                )
            }

            let mode = status.st_mode & S_IFMT
            if mode == S_IFDIR {
                entries.append(contentsOf: try scanDirectory(rootBytes: rootBytes, relativeBytes: childRelative))
            } else if mode == S_IFREG {
                let fileHash = try hashFile(absoluteBytes: childAbsolute)
                entries.append(.file(path: Data([46, 47] + childRelative), sha256: fileHash))
            } else if mode == S_IFLNK {
                let target = try readLink(absoluteBytes: childAbsolute)
                entries.append(.symbolicLink(path: Data([46, 47] + childRelative), target: Data(target)))
            }
        }
        return entries
    }

    // shasum prefixes the digest with a backslash and escapes LF and backslash in file paths.
    private static func escapeFilePathForShasum(_ path: [UInt8]) -> (bytes: [UInt8], escaped: Bool) {
        guard path.contains(92) || path.contains(10) else {
            return (path, false)
        }
        var escaped: [UInt8] = []
        for byte in path {
            if byte == 92 {
                escaped.append(contentsOf: [92, 92])
            } else if byte == 10 {
                escaped.append(contentsOf: [92, 110])
            } else {
                escaped.append(byte)
            }
        }
        return (escaped, true)
    }

    private static func hashFile(absoluteBytes: [UInt8]) throws -> Data {
        let descriptor = withCPath(absoluteBytes) { open($0, O_RDONLY) }
        guard descriptor >= 0 else {
            let number = errno
            throw TreeHashError.posixError(
                path: String(decoding: absoluteBytes, as: UTF8.self),
                operation: "open",
                errno: number
            )
        }
        defer { close(descriptor) }

        var sha = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBufferPointer { pointer in
                read(descriptor, pointer.baseAddress, pointer.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                let number = errno
                throw TreeHashError.posixError(
                    path: String(decoding: absoluteBytes, as: UTF8.self),
                    operation: "read",
                    errno: number
                )
            }
            buffer.withUnsafeBufferPointer { pointer in
                let bytes = UnsafeRawBufferPointer(start: pointer.baseAddress, count: count)
                sha.update(bufferPointer: bytes)
            }
        }
        return Data(sha.finalize())
    }

    private static func readLink(absoluteBytes: [UInt8]) throws -> [UInt8] {
        var capacity = 256
        while true {
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = withCPath(absoluteBytes) { path in
                buffer.withUnsafeMutableBufferPointer { pointer in
                    readlink(path, pointer.baseAddress, pointer.count)
                }
            }
            if count < 0 {
                let number = errno
                throw TreeHashError.posixError(
                    path: String(decoding: absoluteBytes, as: UTF8.self),
                    operation: "readlink",
                    errno: number
                )
            }
            if count < capacity {
                return buffer.prefix(count).map { UInt8(bitPattern: $0) }
            }
            capacity *= 2
        }
    }

    private static func joinBytes(_ root: [UInt8], _ relative: [UInt8]) -> [UInt8] {
        if relative.isEmpty { return root }
        if root.last == 47 { return root + relative }
        return root + [47] + relative
    }

    private static func withCPath<T>(_ bytes: [UInt8], _ body: (UnsafePointer<CChar>) -> T) -> T {
        let cBytes = bytes.map { CChar(bitPattern: $0) } + [0]
        return cBytes.withUnsafeBufferPointer { pointer in
            body(pointer.baseAddress!)
        }
    }

    private static func update(_ sha: inout SHA256, bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { pointer in
            sha.update(bufferPointer: UnsafeRawBufferPointer(pointer))
        }
    }

    private static func lexicographicallyPrecedes(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        lhs.lexicographicallyPrecedes(rhs)
    }
}
