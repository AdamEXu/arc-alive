import Foundation

/// `~/Library/Application Support/Arc Alive/import-pending.json`, shared with
/// the dylib. While `state` is `placing` the swap may be half done and the
/// importer puts the old profile back. Once `imported`, the dylib deletes
/// `aside` after Arc has run healthily with the imported data.
public struct ImportRecord: Codable, Equatable {
    public static let fileName = "import-pending.json"
    public static let asidePrefix = "Arc profile before import "

    public enum State: String, Codable {
        case placing
        case imported
    }

    public var version: Int = 1
    public var source: String
    public var state: State
    public var aside: String?
    public var profile: String
    public var spaceIDs: [String]
    public var importedAt: String
    /// Set before "Arc Safe Storage" is changed: from then on, logins and
    /// cookies saved in the aside profile may no longer decrypt.
    public var keychainReplaced: Bool?

    enum CodingKeys: String, CodingKey {
        case version, source, state, aside, profile
        case spaceIDs = "space_ids"
        case importedAt = "imported_at"
        case keychainReplaced = "keychain_replaced"
    }

    public init(source: String, state: State, aside: String?, profile: String, spaceIDs: [String], importedAt: String,
                keychainReplaced: Bool? = nil) {
        self.source = source
        self.state = state
        self.aside = aside
        self.profile = profile
        self.spaceIDs = spaceIDs
        self.importedAt = importedAt
        self.keychainReplaced = keychainReplaced
    }

    public static func load(from url: URL) -> ImportRecord? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try? JSONDecoder().decode(ImportRecord.self, from: data)
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Held for a whole importer run, so a second run cannot touch the same
/// profiles, and so any `import.*` work folder found meanwhile is a leftover.
public final class ImportLock {
    public static let fileName = "import-run.lock"
    private var descriptor: Int32

    public init(support: URL) throws {
        let path = support.appendingPathComponent(Self.fileName).path
        descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ImportError.fileSystem("cannot open \(path): \(String(cString: strerror(errno)))") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            descriptor = -1
            throw ImportError.busy("another arc-alive-import is running")
        }
    }

    public func release() {
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
    }

    deinit { release() }
}
