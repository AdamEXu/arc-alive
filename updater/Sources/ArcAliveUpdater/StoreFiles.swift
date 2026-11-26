import Foundation
import Darwin

public struct StoreLayout: Equatable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var storeFile: URL { root.appendingPathComponent("store.json") }
    public var stateFile: URL { root.appendingPathComponent("state.json") }
    public var manifestCacheFile: URL { root.appendingPathComponent("manifest-cache.json") }
    public var runLockFile: URL { root.appendingPathComponent("run.lock") }
    public var activeLink: URL { root.appendingPathComponent("Active") }
    public var generationsDirectory: URL { root.appendingPathComponent("Generations") }
    public var enginesDirectory: URL { root.appendingPathComponent("Engines.noindex") }
    public var runtimesDirectory: URL { root.appendingPathComponent("Runtimes") }
    public var stagingDirectory: URL { root.appendingPathComponent("Staging") }
    public var updateLockFile: URL { stagingDirectory.appendingPathComponent("update.lock") }

    public func engineDirectory(serial: UInt64) -> URL {
        enginesDirectory.appendingPathComponent(String(serial), isDirectory: true)
    }

    public func runtimeDirectory(serial: UInt64) -> URL {
        runtimesDirectory.appendingPathComponent(String(serial), isDirectory: true)
    }

    public func generationDirectory(_ number: Int) -> URL {
        generationsDirectory.appendingPathComponent(String(number), isDirectory: true)
    }
}

public enum AtomicFileWriter {
    public static func write(_ data: Data, to url: URL, mode: mode_t = 0o644) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let path = temporary.path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, mode)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var success = false
        defer {
            close(descriptor)
            if !success { try? FileManager.default.removeItem(at: temporary) }
        }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += count
            }
        }
        if fsync(descriptor) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if rename(path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        success = true
        fsyncDirectory(directory)
    }

    private static func fsyncDirectory(_ url: URL) {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
        if descriptor >= 0 {
            fsync(descriptor)
            close(descriptor)
        }
    }
}

public final class UpdateLock {
    private let descriptor: Int32
    private let path: String

    public init(layout: StoreLayout) throws {
        try FileManager.default.createDirectory(at: layout.stagingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        path = layout.updateLockFile.path
        descriptor = open(path, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let number = errno
            close(descriptor)
            if number == EWOULDBLOCK || number == EAGAIN {
                throw UpdaterError.lockBusy
            }
            throw POSIXError(POSIXErrorCode(rawValue: number) ?? .EIO)
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

public enum StateStore {
    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func loadMetadata(layout: StoreLayout) throws -> StoreMetadata {
        guard FileManager.default.fileExists(atPath: layout.storeFile.path) else {
            throw UpdaterError.storeNotInitialized(layout.root.path)
        }
        do {
            return try decoder().decode(StoreMetadata.self, from: Data(contentsOf: layout.storeFile))
        } catch {
            throw UpdaterError.invalidStore("store.json: \(error)")
        }
    }

    public static func saveMetadata(_ metadata: StoreMetadata, layout: StoreLayout) throws {
        try AtomicFileWriter.write(encoder().encode(metadata), to: layout.storeFile)
    }

    public static func loadState(layout: StoreLayout) throws -> UpdateState {
        guard FileManager.default.fileExists(atPath: layout.stateFile.path) else {
            return UpdateState()
        }
        do {
            let state = try decoder().decode(UpdateState.self, from: Data(contentsOf: layout.stateFile))
            guard state.version == 1 else {
                throw UpdaterError.corruptState("unsupported version \(state.version)")
            }
            return state
        } catch let error as UpdaterError {
            throw error
        } catch {
            throw UpdaterError.corruptState("state.json: \(error)")
        }
    }

    public static func saveState(_ state: UpdateState, layout: StoreLayout) throws {
        try AtomicFileWriter.write(encoder().encode(state), to: layout.stateFile)
    }

    public static func loadGenerationMetadata(at url: URL) throws -> GenerationMetadata {
        try decoder().decode(GenerationMetadata.self, from: Data(contentsOf: url))
    }

    public static func saveGenerationMetadata(_ metadata: GenerationMetadata, at url: URL) throws {
        try AtomicFileWriter.write(encoder().encode(metadata), to: url)
    }
}
