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

    enum CodingKeys: String, CodingKey {
        case version, source, state, aside, profile
        case spaceIDs = "space_ids"
        case importedAt = "imported_at"
    }

    public init(source: String, state: State, aside: String?, profile: String, spaceIDs: [String], importedAt: String) {
        self.source = source
        self.state = state
        self.aside = aside
        self.profile = profile
        self.spaceIDs = spaceIDs
        self.importedAt = importedAt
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
