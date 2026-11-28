import Darwin
import Foundation

public struct UserActivationRecord: Codable, Equatable, Sendable {
    public var releaseID: String
    public var build: UInt64?
    public var fromGeneration: Int
    public var toGeneration: Int
    public var at: Date
    public var trigger: String
    public var announced: Bool

    public init(releaseID: String, build: UInt64?, fromGeneration: Int, toGeneration: Int, at: Date, trigger: String, announced: Bool = false) {
        self.releaseID = releaseID
        self.build = build
        self.fromGeneration = fromGeneration
        self.toGeneration = toGeneration
        self.at = at
        self.trigger = trigger
        self.announced = announced
    }

    enum CodingKeys: String, CodingKey {
        case releaseID = "release_id"
        case build
        case fromGeneration = "from_generation"
        case toGeneration = "to_generation"
        case at
        case trigger
        case announced
    }
}

public struct PendingNotice: Codable, Equatable, Sendable {
    public var kind: String
    public var releaseID: String?
    public var at: Date

    public init(kind: String, releaseID: String?, at: Date) {
        self.kind = kind
        self.releaseID = releaseID
        self.at = at
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case releaseID = "release_id"
        case at
    }
}

public struct ProfileFingerprintEntry: Codable, Equatable, Sendable {
    public var path: String
    public var exists: Bool
    public var type: String
    public var size: Int64
    public var inode: UInt64
    public var mtimeNanoseconds: Int64
    public var symlinkTarget: String?

    public init(path: String, exists: Bool, type: String, size: Int64, inode: UInt64, mtimeNanoseconds: Int64, symlinkTarget: String? = nil) {
        self.path = path
        self.exists = exists
        self.type = type
        self.size = size
        self.inode = inode
        self.mtimeNanoseconds = mtimeNanoseconds
        self.symlinkTarget = symlinkTarget
    }

    enum CodingKeys: String, CodingKey {
        case path
        case exists
        case type
        case size
        case inode
        case mtimeNanoseconds = "mtime_nanoseconds"
        case symlinkTarget = "symlink_target"
    }
}

public struct ProfileFingerprint: Codable, Equatable, Sendable {
    public var algorithm: Int
    public var entries: [ProfileFingerprintEntry]

    public init(entries: [ProfileFingerprintEntry]) {
        algorithm = 1
        self.entries = entries.sorted { $0.path < $1.path }
    }
}

public struct ProfileBackupState: Codable, Equatable, Sendable {
    public var id: String
    public var path: String
    public var profilePath: String
    public var engineSerial: UInt64
    public var generation: Int
    public var engineName: String
    public var createdAt: Date
    public var fingerprint: ProfileFingerprint

    public init(id: String, path: String, profilePath: String, engineSerial: UInt64, generation: Int, engineName: String, createdAt: Date, fingerprint: ProfileFingerprint) {
        self.id = id
        self.path = path
        self.profilePath = profilePath
        self.engineSerial = engineSerial
        self.generation = generation
        self.engineName = engineName
        self.createdAt = createdAt
        self.fingerprint = fingerprint
    }

    enum CodingKeys: String, CodingKey {
        case id
        case path
        case profilePath = "profile_path"
        case engineSerial = "engine_serial"
        case generation
        case engineName = "engine_name"
        case createdAt = "created_at"
        case fingerprint
    }
}

public struct ProfileRestoreState: Codable, Equatable, Sendable {
    public var backupPath: String
    public var profilePath: String
    public var temporaryPath: String
    public var asidePath: String
    public var copyComplete: Bool
    public var currentMovedAside: Bool
    public var restored: Bool

    public init(backupPath: String, profilePath: String, temporaryPath: String, asidePath: String, copyComplete: Bool = false, currentMovedAside: Bool = false, restored: Bool = false) {
        self.backupPath = backupPath
        self.profilePath = profilePath
        self.temporaryPath = temporaryPath
        self.asidePath = asidePath
        self.copyComplete = copyComplete
        self.currentMovedAside = currentMovedAside
        self.restored = restored
    }

    enum CodingKeys: String, CodingKey {
        case backupPath = "backup_path"
        case profilePath = "profile_path"
        case temporaryPath = "temporary_path"
        case asidePath = "aside_path"
        case copyComplete = "copy_complete"
        case currentMovedAside = "current_moved_aside"
        case restored
    }
}

public struct UserState: Codable, Equatable, Sendable {
    public var version: Int
    public var lastEngineSerial: UInt64?
    public var cleanExit: Bool
    public var relaunchRequestedAt: Date?
    public var lastActivation: UserActivationRecord?
    public var pendingNotice: PendingNotice?
    public var announced: [String: [String]]
    public var profileBackup: ProfileBackupState?
    public var profileRestore: ProfileRestoreState?

    public init() {
        version = 1
        lastEngineSerial = nil
        cleanExit = false
        relaunchRequestedAt = nil
        lastActivation = nil
        pendingNotice = nil
        announced = [:]
        profileBackup = nil
        profileRestore = nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        lastEngineSerial = try container.decodeIfPresent(UInt64.self, forKey: .lastEngineSerial)
        cleanExit = try container.decodeIfPresent(Bool.self, forKey: .cleanExit) ?? false
        relaunchRequestedAt = try container.decodeIfPresent(Date.self, forKey: .relaunchRequestedAt)
        lastActivation = try container.decodeIfPresent(UserActivationRecord.self, forKey: .lastActivation)
        pendingNotice = try container.decodeIfPresent(PendingNotice.self, forKey: .pendingNotice)
        announced = Self.decodeAnnounced(container)
        profileBackup = try container.decodeIfPresent(ProfileBackupState.self, forKey: .profileBackup)
        profileRestore = try container.decodeIfPresent(ProfileRestoreState.self, forKey: .profileRestore)
    }

    public static let installFailedScope = "install_failed"

    // Older stand-ins wrote `{"rollback:<at>": true}`; any value that is not a list of strings is repaired
    // here (the dylib's sanitizer in updategate.m applies the same rule) instead of failing every command.
    private static func decodeAnnounced(_ container: KeyedDecodingContainer<CodingKeys>) -> [String: [String]] {
        if let value = try? container.decodeIfPresent([String: [String]].self, forKey: .announced) {
            return value ?? [:]
        }
        guard let raw = try? container.decodeIfPresent([String: LenientJSON].self, forKey: .announced) else { return [:] }
        var result: [String: [String]] = [:]
        var legacy: [String] = []
        for (key, value) in raw {
            if case .array(let items) = value {
                result[key] = items.compactMap { item in
                    if case .string(let string) = item { return string }
                    return nil
                }
            } else if key.hasPrefix("rollback:") || key.hasPrefix("relaunch:") {
                legacy.append(key)
            }
        }
        var list = result[installFailedScope] ?? []
        for key in legacy.sorted() where !list.contains(key) {
            list.append(key)
        }
        if !list.isEmpty { result[installFailedScope] = list }
        return result
    }

    enum CodingKeys: String, CodingKey {
        case version
        case lastEngineSerial = "last_engine_serial"
        case cleanExit = "clean_exit"
        case relaunchRequestedAt = "relaunch_requested_at"
        case lastActivation = "last_activation"
        case pendingNotice = "pending_notice"
        case announced
        case profileBackup = "profile_backup"
        case profileRestore = "profile_restore"
    }
}

private enum LenientJSON: Decodable {
    case string(String)
    case array([LenientJSON])
    case other

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([LenientJSON].self) {
            self = .array(array)
        } else {
            self = .other
        }
    }
}

public enum UserStateStore {
    public static func defaultSupportDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Arc Alive", isDirectory: true)
    }

    public static func defaultProfileDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Arc", isDirectory: true)
    }

    public static func defaultUserStateFile() -> URL {
        defaultSupportDirectory().appendingPathComponent("user-state.json")
    }

    /// Chromium keeps a profile's disk caches under ~/Library/Caches/<name> when the profile is
    /// ~/Library/Application Support/<name>; other profile locations have no known cache directory.
    public static func engineCacheDirectory(forProfile profile: URL) -> URL? {
        let components = profile.standardizedFileURL.pathComponents
        guard components.count >= 4,
              components[components.count - 2] == "Application Support",
              components[components.count - 3] == "Library" else { return nil }
        let library = URL(fileURLWithPath: NSString.path(withComponents: Array(components.dropLast(2))), isDirectory: true)
        return library.appendingPathComponent("Caches", isDirectory: true).appendingPathComponent(components[components.count - 1], isDirectory: true)
    }

    public static func defaultBackupRoot() -> URL {
        defaultSupportDirectory().appendingPathComponent("Profile Backups", isDirectory: true)
    }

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

    public static func load(from url: URL) throws -> UserState {
        guard FileManager.default.fileExists(atPath: url.path) else { return UserState() }
        do {
            let state = try decoder().decode(UserState.self, from: Data(contentsOf: url))
            guard state.version == 1 else {
                throw UpdaterError.corruptState("unsupported user-state version \(state.version)")
            }
            return state
        } catch let error as UpdaterError {
            throw error
        } catch {
            throw UpdaterError.corruptState("user-state.json: \(error)")
        }
    }

    public static func save(_ state: UserState, to url: URL) throws {
        try AtomicFileWriter.write(encoder().encode(state), to: url, mode: 0o600)
    }

    public static func lockFile(for url: URL) -> URL {
        url.appendingPathExtension("lock")
    }

    /// Every writer of user-state.json, the dylib included, holds an exclusive flock on
    /// `lockFile(for:)` around its read-modify-write; otherwise concurrent writers lose fields.
    @discardableResult
    public static func update<T>(at url: URL, _ body: (inout UserState) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = try BlockingFileLock(url: lockFile(for: url))
        return try withExtendedLifetime(lock) {
            var state = try load(from: url)
            let result = try body(&state)
            try save(state, to: url)
            return result
        }
    }
}

public enum ProfileFingerprinter {
    private static let databaseFiles = [
        "Preferences",
        "Secure Preferences",
        "Web Data",
        "Web Data-journal",
        "Web Data-wal",
        "History",
        "History-journal",
        "History-wal",
        "Login Data",
        "Login Data-journal",
        "Login Data-wal",
        "Cookies",
        "Cookies-journal",
        "Cookies-wal",
        "Favicons",
        "Favicons-journal",
        "Favicons-wal",
        "Top Sites",
        "Top Sites-journal",
        "Shortcuts",
        "Shortcuts-journal",
        "Network/Cookies",
        "Network/Cookies-journal",
        "Network/Cookies-wal",
        "Network/Network Persistent State"
    ]

    public static func capture(profileRoot: URL) throws -> ProfileFingerprint {
        let root = profileRoot.standardizedFileURL
        var relativePaths = Set<String>()
        for layoutRoot in ["User Data", ""] {
            let prefix = layoutRoot.isEmpty ? "" : "\(layoutRoot)/"
            let layoutURL = layoutRoot.isEmpty ? root : root.appendingPathComponent(layoutRoot, isDirectory: true)
            relativePaths.insert("\(prefix)Local State")
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: layoutURL.path) else { continue }
            for name in names where name == "Default" || name.hasPrefix("Profile ") {
                var status = stat()
                guard lstat(layoutURL.appendingPathComponent(name).path, &status) == 0,
                      status.st_mode & S_IFMT == S_IFDIR else { continue }
                relativePaths.insert("\(prefix)\(name)/Network")
                for file in databaseFiles {
                    relativePaths.insert("\(prefix)\(name)/\(file)")
                }
                for directory in [name, "\(name)/Network"] {
                    let entries = (try? FileManager.default.contentsOfDirectory(atPath: layoutURL.appendingPathComponent(directory).path)) ?? []
                    for entry in entries {
                        relativePaths.insert("\(prefix)\(directory)/\(entry)")
                    }
                }
            }
        }
        let entries = try relativePaths.map { try entry(root: root, relativePath: $0) }
        return ProfileFingerprint(entries: entries)
    }

    private static func entry(root: URL, relativePath: String) throws -> ProfileFingerprintEntry {
        let url = root.appendingPathComponent(relativePath)
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            if errno == ENOENT {
                return ProfileFingerprintEntry(path: relativePath, exists: false, type: "missing", size: 0, inode: 0, mtimeNanoseconds: 0)
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let type: String
        switch status.st_mode & S_IFMT {
        case S_IFREG: type = "file"
        case S_IFDIR: type = "directory"
        case S_IFLNK: type = "symlink"
        default: type = "other"
        }
        let target = type == "symlink" ? try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) : nil
        let nanoseconds = Int64(status.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(status.st_mtimespec.tv_nsec)
        return ProfileFingerprintEntry(
            path: relativePath,
            exists: true,
            type: type,
            size: Int64(status.st_size),
            inode: UInt64(status.st_ino),
            mtimeNanoseconds: nanoseconds,
            symlinkTarget: target
        )
    }
}
