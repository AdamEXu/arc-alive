import ArcAliveImport
import Foundation
import Testing

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

enum Fake {
    static let safeStorageSecret = Data("fake-safe-storage-secret".utf8)
    static let labelKey = Data((0..<32).map { UInt8($0) })
    static let oldArcSecret = Data("old-arc-secret-24bytes!!".utf8)
}

final class TempDirectory {
    let url: URL

    init(_ name: String = "arc-alive-import") throws {
        let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
        url = base.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

final class MemorySecrets: SecretStore {
    var items: [String: Data] = [:]
    var failReplace = false
    var beforeReplace: (() -> Void)?

    func readSecret(service: String, account: String) throws -> Data {
        guard let data = items["\(service)/\(account)"] else { throw ImportError.sourceMissing(service) }
        return data
    }

    func replaceSecret(service: String, account: String, secret: Data, trustedApps: [String]) throws -> SecretReplacement {
        beforeReplace?()
        if failReplace { throw ImportError.keychainDenied(service) }
        let key = "\(service)/\(account)"
        let existed = items[key] != nil
        items[key] = secret
        return existed ? .updated : .created
    }
}

final class FakeProcesses: ProcessChecker {
    var running: [String: [String]] = [:]
    func running(app bundleName: String) -> [String] { running[bundleName] ?? [] }
}

func sequentialIDs() -> () -> String {
    var counter = 0
    return {
        counter += 1
        return String(format: "00000000-0000-4000-8000-%012d", counter)
    }
}

func fixtureURL(_ name: String) throws -> URL {
    guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures") else {
        throw TestFailure(description: "missing fixture \(name)")
    }
    return url
}

/// Builds Dia data from the recovered TabStore schema with synthetic rows.
enum SyntheticDia {
    static func rawKey(profile: String = "Default", fileName: String = "tabs.db") throws -> Data {
        let root = try KeyDerivation.oscryptKey(safeStorageSecret: Fake.safeStorageSecret)
        let label = KeyDerivation.databaseLabel(scope: .profile(profile), fileName: fileName)
        return KeyDerivation.sqlcipherRawKey(try KeyDerivation.databaseKey(rootKey: root, label: label, labelKey: Fake.labelKey))
    }

    /// Work space: a favorite, pinned folders (nested, live), a split, a chat;
    /// open tabs with an unsupported URL, a group, a deleted tab and a task.
    /// Side Projects: one open tab.
    static func makeTabsDB(at url: URL, key: Data) throws {
        let db = try SQLCipherDatabase(path: url.path, rawKey: key, create: true)
        try db.execute("PRAGMA journal_mode = WAL")
        try db.execute(try String(contentsOf: fixtureURL("tabstore-schema.sql"), encoding: .utf8))
        try db.execute("""
        INSERT INTO spaces VALUES ('S-WORK', 'Work', '2026-01-01 10:00:00.000', '2026-01-01 10:00:00.000', 'neutral', NULL);
        INSERT INTO spaces VALUES ('S-SIDE', 'Side Projects', '2026-02-01 10:00:00.000', '2026-02-01 10:00:00.000', 'blue', 0.5);
        INSERT INTO windows VALUES ('W1', 3, 'T7', 'S-WORK');
        """)
        var nodeID: Int64 = 0
        func node(_ kind: String, _ entity: String, parent: Int64?, order: Int64, space: String, deleted: Bool = false) throws -> Int64 {
            nodeID += 1
            try db.run("INSERT INTO nodes (id, kind, entity_id, parent_id, \"order\", deleted_at, space_id) VALUES (?, ?, ?, ?, ?, ?, ?)", [
                .integer(nodeID), .text(kind), .text(entity), parent.map(SQLValue.integer) ?? .null, .integer(order),
                deleted ? .text("2026-03-01 00:00:00.000") : .null, .text(space)
            ])
            return nodeID
        }
        func tab(_ id: String, parent: Int64, order: Int64, space: String, deleted: Bool = false, widths: String? = nil) throws -> Int64 {
            let n = try node("tab", id, parent: parent, order: order, space: space, deleted: deleted)
            try db.run("INSERT INTO tabs (id, node_id, creation_date, split_view_widths) VALUES (?, ?, '2026-01-05 12:00:00.000', ?)",
                       [.text(id), .integer(n), widths.map(SQLValue.text) ?? .null])
            return n
        }
        func pane(_ id: String, tab: Int64, order: Int64 = 0, space: String, url: String?, title: String?,
                  customTitle: String? = nil, icon: String? = nil, variant: String = "web") throws {
            let n = try node("content_pane", id, parent: tab, order: order, space: space)
            try db.run("INSERT INTO content_panes (id, node_id, creation_date, custom_title, custom_icon, variant) VALUES (?, ?, '2026-01-06 12:00:00.000', ?, ?, ?)",
                       [.text(id), .integer(n), customTitle.map(SQLValue.text) ?? .null, icon.map(SQLValue.text) ?? .null, .text(variant)])
            if let url {
                try db.run("INSERT INTO web_contents (content_pane_id, url, title) VALUES (?, ?, ?)", [.text(id), .text(url), title.map(SQLValue.text) ?? .null])
            }
        }
        func group(_ id: String, title: String?, parent: Int64, order: Int64, space: String) throws -> Int64 {
            let n = try node("group", id, parent: parent, order: order, space: space)
            try db.run("INSERT INTO tab_groups (id, node_id, creation_date, title) VALUES (?, ?, '2026-01-04 09:00:00.000', ?)",
                       [.text(id), .integer(n), title.map(SQLValue.text) ?? .null])
            return n
        }

        let favorites = try node("favorites", "F-WORK", parent: nil, order: 0, space: "S-WORK")
        let pinned = try node("pinned_container", "P-WORK", parent: nil, order: 0, space: "S-WORK")
        let window = try node("window", "W1", parent: nil, order: 0, space: "S-WORK")
        let sideWindow = try node("window", "W1", parent: nil, order: 0, space: "S-SIDE")
        _ = try node("pinned_container", "P-SIDE", parent: nil, order: 0, space: "S-SIDE")

        try pane("C1", tab: try tab("T1", parent: favorites, order: 0, space: "S-WORK"), space: "S-WORK", url: "https://github.com/", title: "GitHub")

        let reading = try group("G1", title: "Reading", parent: pinned, order: 0, space: "S-WORK")
        try pane("C2", tab: try tab("T2", parent: reading, order: 0, space: "S-WORK"), space: "S-WORK",
                 url: "https://example.com/docs", title: "Example Docs", customTitle: "Docs", icon: "📚")
        let deep = try group("G2", title: "Deep", parent: reading, order: 1, space: "S-WORK")
        try pane("C3", tab: try tab("T3", parent: deep, order: 0, space: "S-WORK"), space: "S-WORK", url: "https://example.org/deep", title: "Deep Page")
        let split = try tab("T4", parent: pinned, order: 1, space: "S-WORK", widths: "[3, 2]")
        try pane("C4a", tab: split, order: 0, space: "S-WORK", url: "https://left.example/", title: "Left")
        try pane("C4b", tab: split, order: 1, space: "S-WORK", url: "https://right.example/", title: "Right")
        let chatTab = try tab("T5", parent: pinned, order: 2, space: "S-WORK")
        try pane("C5", tab: chatTab, space: "S-WORK", url: nil, title: nil, variant: "supertab")
        try db.run("INSERT INTO supertabs (id, content_pane_id, blind_id, title, session_id) VALUES ('ST1', 'C5', 'b', 'Trip plan', 's')", [])
        let live = try group("G3", title: "GitHub PRs", parent: pinned, order: 3, space: "S-WORK")
        try db.run("INSERT INTO live_folders (group_id, data_source_type) VALUES ('G3', 'github')", [])
        try pane("C6", tab: try tab("T6", parent: live, order: 0, space: "S-WORK"), space: "S-WORK", url: "https://github.com/pulls", title: "Pulls")

        try pane("C7", tab: try tab("T7", parent: window, order: 0, space: "S-WORK"), space: "S-WORK", url: "https://news.example/", title: "News")
        try db.run("INSERT INTO assistant_sessions (id, tab_id, blind_id) VALUES ('A1', 'T7', 'b')", [])
        try pane("C8", tab: try tab("T8", parent: window, order: 1, space: "S-WORK"), space: "S-WORK", url: "dia://settings", title: "Settings")
        let openGroup = try group("G4", title: "Open group", parent: window, order: 2, space: "S-WORK")
        try pane("C9", tab: try tab("T9", parent: openGroup, order: 0, space: "S-WORK"), space: "S-WORK", url: "https://grouped.example/", title: "Grouped")
        try pane("C10", tab: try tab("T10", parent: window, order: 3, space: "S-WORK", deleted: true), space: "S-WORK", url: "https://deleted.example/", title: "Gone")
        let taskTab = try tab("T11", parent: window, order: 4, space: "S-WORK")
        try pane("C11", tab: taskTab, space: "S-WORK", url: nil, title: nil, variant: "task")
        try db.run("INSERT INTO tab_tasks (content_pane_id, task_id) VALUES ('C11', 'task-1')", [])

        try pane("C12", tab: try tab("T12", parent: sideWindow, order: 0, space: "S-SIDE"), space: "S-SIDE", url: "https://side.example/", title: "Side")
        db.close()
    }

    /// A Dia `User Data` tree: Default (Work) with tabs.db and Chromium
    /// files, plus the temporary SSO profile Dia's onboarding creates.
    static func makeUserData(home: URL) throws -> URL {
        let fm = FileManager.default
        let root = DiaReader.dataRoot(home: home)
        let profile = root.appendingPathComponent("Default")
        try fm.createDirectory(at: profile.appendingPathComponent("Network"), withIntermediateDirectories: true)
        try fm.createDirectory(at: profile.appendingPathComponent("Cache/Cache_Data"), withIntermediateDirectories: true)
        try fm.createDirectory(at: profile.appendingPathComponent("Local Storage/leveldb"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Profile 2"), withIntermediateDirectories: true)
        let localState: [String: Any] = [
            "profile": [
                "info_cache": ["Default": ["name": "Work"], "Profile 2": ["name": "Embedded_SSO_Temp"]],
                "profiles_order": ["Default", "Profile 2"],
                "profile_basenames_deleted": ["Profile 1"]
            ]
        ]
        try JSONSerialization.data(withJSONObject: localState).write(to: root.appendingPathComponent("Local State"))
        try Data("158.0.8127.89".utf8).write(to: root.appendingPathComponent("Last Version"))
        try Data("link rules".utf8).write(to: root.appendingPathComponent("external_link_rules.db"))
        for name in ["Preferences", "Secure Preferences", "Bookmarks", "History", "Login Data", "Web Data", "Favicons",
                     "Network/Cookies", "Local Storage/leveldb/000003.log", "Cache/Cache_Data/index", "key_value_store.db", "assistant.db"] {
            try Data("synthetic \(name)".utf8).write(to: profile.appendingPathComponent(name))
        }
        try Data("{}".utf8).write(to: root.appendingPathComponent("Profile 2/Preferences"))
        try makeTabsDB(at: profile.appendingPathComponent("tabs.db"), key: try rawKey())
        return root
    }

    /// A stand-in Dia.app whose executable carries decoy base64 tokens and
    /// the label key the synthetic databases were made with.
    static func makeApp(at app: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/Other.framework/Versions/A"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "company.thebrowser.dia", "CFBundleShortVersionString": "1.58.2"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        var binary = Data([0xcf, 0xfa, 0xed, 0xfe])
        binary.append(Data(repeating: 0, count: 512))
        for decoy in 0..<5 {
            binary.append(Data("\0".utf8))
            binary.append(Data(Data((0..<32).map { UInt8(200 - $0 - decoy) }).base64EncodedString().utf8))
        }
        binary.append(Data("\0".utf8))
        binary.append(Data(Fake.labelKey.base64EncodedString().utf8))
        binary.append(Data("\0trailing".utf8))
        try binary.write(to: app.appendingPathComponent("Contents/MacOS/Dia"))
        var other = Data([0xcf, 0xfa, 0xed, 0xfe])
        other.append(Data("\0\(Data(repeating: 7, count: 32).base64EncodedString())\0".utf8))
        try other.write(to: app.appendingPathComponent("Contents/Frameworks/Other.framework/Versions/A/Other"))
    }
}
