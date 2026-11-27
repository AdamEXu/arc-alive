@testable import ArcAliveImport
import Foundation
import Testing

struct TabStoreMappingTests {
    func mapSynthetic() throws -> DiaTabStoreMapper.Result {
        let dir = try TempDirectory()
        let path = dir.url.appendingPathComponent("tabs.db")
        try SyntheticDia.makeTabsDB(at: path, key: try SyntheticDia.rawKey())
        let db = try SQLCipherDatabase(path: path.path, rawKey: try SyntheticDia.rawKey())
        defer { db.close() }
        return try DiaTabStoreMapper(profileID: "Default", profileName: "Work").map(db)
    }

    @Test func spacesInCreationOrder() throws {
        let result = try mapSynthetic()
        #expect(result.workspaces.map(\.title) == ["Work", "Side Projects"])
        #expect(result.workspaces.map(\.sourceID) == ["S-WORK", "S-SIDE"])
    }

    @Test func pinnedTreeKeepsFoldersSplitsAndOrder() throws {
        let work = try mapSynthetic().workspaces[0]
        #expect(work.pinned.count == 3)
        guard case .folder(let reading) = work.pinned[0] else { throw TestFailure(description: "expected folder") }
        #expect(reading.title == "Reading")
        guard case .tab(let docs) = reading.children[0], case .folder(let deep) = reading.children[1] else {
            throw TestFailure(description: "unexpected Reading children \(reading.children)")
        }
        #expect(docs == TabNode(url: "https://example.com/docs", title: "Example Docs", customTitle: "Docs", customEmoji: "📚",
                                createdAt: docs.createdAt))
        #expect(docs.createdAt != nil)
        #expect(deep.children == [.tab(TabNode(url: "https://example.org/deep", title: "Deep Page", createdAt: deep.children[0].firstTab?.createdAt))])
        guard case .split(let split) = work.pinned[1] else { throw TestFailure(description: "expected split") }
        #expect(split.tabs.map(\.url) == ["https://left.example/", "https://right.example/"])
        #expect(split.widthFactors == [0.6, 0.4])
        guard case .folder(let live) = work.pinned[2] else { throw TestFailure(description: "expected live folder as folder") }
        #expect(live.title == "GitHub PRs")
        #expect(live.children.count == 1)
    }

    @Test func favoritesAndOpenTabs() throws {
        let result = try mapSynthetic()
        let work = result.workspaces[0]
        #expect(work.favorites.map(\.firstTab?.url) == ["https://github.com/"])
        #expect(work.unpinned.map(\.firstTab?.url) == ["https://news.example/", "https://grouped.example/"])
        #expect(result.workspaces[1].unpinned.map(\.firstTab?.url) == ["https://side.example/"])
        #expect(result.workspaces[1].pinned.isEmpty)
    }

    @Test func skippedItemsAreReported() throws {
        let kinds = try mapSynthetic().skipped.map(\.kind)
        for expected: SkippedItem.Kind in [.chat, .task, .aiSession, .liveFolderReducedToFolder, .unsupportedURL, .folderFlattened] {
            #expect(kinds.contains(expected), "missing \(expected)")
        }
        #expect(!kinds.contains(.emptyTab))
    }

    @Test func deletedNodesAreDropped() throws {
        let result = try mapSynthetic()
        let urls = result.workspaces.flatMap { $0.unpinned + $0.pinned + $0.favorites }.flatMap(\.allURLs)
        #expect(!urls.contains("https://deleted.example/"))
        #expect(!urls.contains("dia://settings"))
    }

    @Test func emojiRecognition() {
        #expect(DiaTabStoreMapper.emoji("📚") == "📚")
        #expect(DiaTabStoreMapper.emoji("star.fill") == nil)
        #expect(DiaTabStoreMapper.emoji("A") == nil)
        #expect(DiaTabStoreMapper.emoji(nil) == nil)
    }
}

extension SidebarNode {
    var firstTab: TabNode? {
        switch self {
        case .tab(let tab): return tab
        case .folder(let folder): return folder.children.first?.firstTab
        case .split(let split): return split.tabs.first
        }
    }

    var allURLs: [String] {
        switch self {
        case .tab(let tab): return [tab.url]
        case .folder(let folder): return folder.children.flatMap(\.allURLs)
        case .split(let split): return split.tabs.map(\.url)
        }
    }
}

struct DiaReaderTests {
    @Test func readsSyntheticProfileWithScannedLabelKey() throws {
        let dir = try TempDirectory()
        let home = dir.url.appendingPathComponent("home")
        _ = try SyntheticDia.makeUserData(home: home)
        let app = dir.url.appendingPathComponent("Dia.app")
        try SyntheticDia.makeApp(at: app)
        let secrets = MemorySecrets()
        secrets.items["Dia Safe Storage/Dia"] = Fake.safeStorageSecret
        let work = dir.url.appendingPathComponent("work")
        let reader = DiaReader(options: .init(home: home, appPath: app, workDirectory: work), secrets: secrets, log: ImportLog(path: nil))
        let snapshot = try reader.read()
        #expect(snapshot.source.version == "1.58.2")
        #expect(snapshot.profiles.map(\.id) == ["Default"])
        #expect(snapshot.workspaceCount == 2)
        #expect(snapshot.tabCount == 9)
        let entries = try #require(snapshot.profiles[0].chromium?.entries)
        #expect(entries.contains("Bookmarks") && entries.contains("Network") && entries.contains("Local Storage"))
        #expect(!entries.contains("tabs.db") && !entries.contains("Cache") && !entries.contains("key_value_store.db") && !entries.contains("assistant.db"))
        #expect(snapshot.profiles[0].chromium?.encryption == DiaReader.safeStorage)
        let kinds = Set(snapshot.skipped.map(\.kind))
        #expect(kinds.isSuperset(of: [.temporaryProfile, .linkRules, .chat]))
        #expect(reader.sourceSecret == Fake.safeStorageSecret)
        let original = try Data(contentsOf: DiaReader.dataRoot(home: home).appendingPathComponent("Default/tabs.db"))
        #expect(original.prefix(6) != Data("SQLite".utf8))
    }

    /// Dia's tabs.db is in WAL mode; committed rows that are still only in
    /// the -wal file must come along with the copy.
    @Test func copiesTheWriteAheadLogWithTheDatabase() throws {
        let dir = try TempDirectory()
        let home = dir.url.appendingPathComponent("home")
        let root = try SyntheticDia.makeUserData(home: home)
        let tabs = root.appendingPathComponent("Default/tabs.db")
        let writer = try SQLCipherDatabase(path: tabs.path, rawKey: try SyntheticDia.rawKey())
        try writer.execute("PRAGMA wal_autocheckpoint = 0")
        try writer.execute("INSERT INTO spaces VALUES ('S-WAL', 'Only In WAL', '2026-03-01 10:00:00.000', '2026-03-01 10:00:00.000', 'neutral', NULL)")
        #expect(FileManager.default.fileExists(atPath: tabs.path + "-wal"))
        let secrets = MemorySecrets()
        secrets.items["Dia Safe Storage/Dia"] = Fake.safeStorageSecret
        let reader = DiaReader(options: .init(home: home, appPath: dir.url.appendingPathComponent("none"), workDirectory: dir.url.appendingPathComponent("work"),
                                              labelKeyOverride: Fake.labelKey), secrets: secrets, log: ImportLog(path: nil))
        let snapshot = try reader.read()
        writer.close()
        #expect(snapshot.profiles[0].workspaces.map(\.title) == ["Work", "Side Projects", "Only In WAL"])
    }

    @Test func wrongSecretFailsWithoutTouchingAnything() throws {
        let dir = try TempDirectory()
        let home = dir.url.appendingPathComponent("home")
        _ = try SyntheticDia.makeUserData(home: home)
        let secrets = MemorySecrets()
        secrets.items["Dia Safe Storage/Dia"] = Data("another-secret-of-24byte".utf8)
        let reader = DiaReader(options: .init(home: home, appPath: dir.url.appendingPathComponent("none"), workDirectory: dir.url.appendingPathComponent("work"), labelKeyOverride: Fake.labelKey),
                               secrets: secrets, log: ImportLog(path: nil))
        #expect(throws: ImportError.self) { _ = try reader.read() }
    }

    @Test func missingDataIsReported() throws {
        let dir = try TempDirectory()
        let reader = DiaReader(options: .init(home: dir.url, appPath: dir.url.appendingPathComponent("none"), workDirectory: dir.url, labelKeyOverride: Fake.labelKey),
                               secrets: MemorySecrets(), log: ImportLog(path: nil))
        #expect(throws: ImportError.self) { _ = try reader.read() }
    }
}
