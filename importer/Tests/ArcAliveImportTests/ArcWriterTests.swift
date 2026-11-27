@testable import ArcAliveImport
import Foundation
import Testing

/// Key sets Arc 1.174.3 wrote, and kept after launching with fresh UUIDs, in
/// the arc-lab acceptance run (StorableSidebar/Windows after launch).
enum AcceptedArcShapes {
    static let item: Set<String> = ["childrenIds", "createdAt", "data", "id", "isUnread", "originatingDevice", "parentID", "title"]
    static let tab: Set<String> = ["savedURL", "savedTitle", "savedMuteStatus", "customInfo"]
    static let splitView: Set<String> = ["itemWidthFactors", "timeLastActiveAt", "customInfo", "layoutOrientation", "focusItemID"]
    static let space: Set<String> = ["id", "title", "profile", "containerIDs", "newContainerIDs", "customInfo"]
    static let sidebarTop: Set<String> = ["sidebar", "version", "firebaseSyncState", "sidebarSyncState"]
    static let mainContainer: Set<String> = ["items", "spaces", "topAppsContainerIDs"]
    static let sidebarSync: Set<String> = ["syncMetadata", "spaceModels", "container", "items"]
    static let firebaseSync: Set<String> = ["publishInProgress", "syncHealthStatus", "currentPublishTransactionRetryCount", "unacknowledgedItemDeletions", "syncData"]
    static let windowsTop: Set<String> = ["lastFocusedSpaceID", "sidebarViewPreferences", "windows", "version"]
    static let window: Set<String> = ["contents", "expandedItems", "itemCreatedDates", "spacesWithCollapsedPinnedSections", "style", "id",
                                      "stayOnTop", "sidebarWidth", "sidebarMode", "focusedSpaceID", "itemLastActiveDates"]

    static var runtimeSampleDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["ARC_UUID_TEST_DIR"] else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("StorableSidebar.after-launch.json").path) ? url : nil
    }
}

func pairs(_ list: [Any]) -> [(String, [String: Any])] {
    stride(from: 0, to: list.count, by: 2).compactMap { index in
        guard let id = list[index] as? String, let object = list[index + 1] as? [String: Any] else { return nil }
        return (id, object)
    }
}

func mainContainer(_ sidebar: [String: Any]) -> [String: Any] {
    ((sidebar["sidebar"] as? [String: Any])?["containers"] as? [Any])?[1] as? [String: Any] ?? [:]
}

func sampleSnapshot() -> MigrationSnapshot {
    let work = Workspace(
        sourceID: "S1", title: "Work",
        favorites: [.tab(TabNode(url: "https://github.com/", title: "GitHub"))],
        pinned: [
            .folder(FolderNode(title: "Reading", children: [
                .tab(TabNode(url: "https://example.com/docs", title: "Example Docs", customTitle: "Docs", customEmoji: "📚")),
                .folder(FolderNode(title: "Deep", children: [.tab(TabNode(url: "https://example.org/deep", title: "Deep"))]))
            ])),
            .split(SplitNode(tabs: [TabNode(url: "https://left.example/", title: "Left"), TabNode(url: "https://right.example/", title: "Right")],
                             widthFactors: [0.6, 0.4]))
        ],
        unpinned: [.tab(TabNode(url: "https://news.example/", title: "News"))])
    let side = Workspace(sourceID: "S2", title: "Side Projects", unpinned: [.tab(TabNode(url: "https://side.example/", title: nil))])
    return MigrationSnapshot(
        source: SourceInfo(browserID: "dia", displayName: "Dia", version: "1.58.2", appPath: nil, profileRoot: "/x"),
        profiles: [BrowsingProfile(id: "Default", displayName: "Work", workspaces: [work, side], chromium: nil)],
        skipped: [])
}

struct ArcSidebarTests {
    let output = ArcSidebarBuilder(makeID: sequentialIDs(), now: Date(timeIntervalSinceReferenceDate: 817_466_366), deviceID: "59F43375-85E1-4CFE-BB8E-E65AEB447D54")
        .build(sampleSnapshot())

    @Test func passesReferentialValidation() throws {
        try ArcSidebarValidator.validate(sidebar: output.sidebar, windows: output.windows)
        #expect(output.spaceIDs.count == 2)
        #expect(output.itemCount == 15)
    }

    @Test func matchesAcceptedShapes() throws {
        #expect(Set(output.sidebar.keys) == AcceptedArcShapes.sidebarTop)
        #expect(Set((output.sidebar["sidebarSyncState"] as? [String: Any] ?? [:]).keys) == AcceptedArcShapes.sidebarSync)
        #expect(Set((output.sidebar["firebaseSyncState"] as? [String: Any] ?? [:]).keys) == AcceptedArcShapes.firebaseSync)
        let main = mainContainer(output.sidebar)
        #expect(Set(main.keys) == AcceptedArcShapes.mainContainer)
        for (_, item) in pairs(main["items"] as? [Any] ?? []) {
            #expect(Set(item.keys) == AcceptedArcShapes.item)
            let data = item["data"] as? [String: Any] ?? [:]
            if let tab = data["tab"] as? [String: Any] { #expect(Set(tab.keys).isSubset(of: AcceptedArcShapes.tab)) }
            if let split = data["splitView"] as? [String: Any] { #expect(Set(split.keys) == AcceptedArcShapes.splitView) }
            if let list = data["list"] as? [String: Any] { #expect(list.isEmpty) }
        }
        for (_, space) in pairs(main["spaces"] as? [Any] ?? []) {
            #expect(Set(space.keys) == AcceptedArcShapes.space)
            #expect((space["containerIDs"] as? [Any])?.first as? String == "unpinned")
        }
        #expect(Set(output.windows.keys) == AcceptedArcShapes.windowsTop)
        let window = try #require((output.windows["windows"] as? [[String: Any]])?.first)
        #expect(Set(window.keys) == AcceptedArcShapes.window)
    }

    @Test func customTitleAndEmojiUseArcFields() throws {
        let items = pairs(mainContainer(output.sidebar)["items"] as? [Any] ?? [])
        let docs = try #require(items.first { (($0.1["data"] as? [String: Any])?["tab"] as? [String: Any])?["savedURL"] as? String == "https://example.com/docs" }?.1)
        #expect(docs["title"] as? String == "Docs")
        let tab = try #require((docs["data"] as? [String: Any])?["tab"] as? [String: Any])
        #expect(tab["savedTitle"] as? String == "Example Docs")
        let icon = try #require((tab["customInfo"] as? [String: Any])?["iconType"] as? [String: Any])
        #expect(icon["emoji_v2"] as? String == "📚")
        #expect(icon["emoji"] as? Int == 0x1F4DA)
        let news = try #require(items.first { (($0.1["data"] as? [String: Any])?["tab"] as? [String: Any])?["savedURL"] as? String == "https://news.example/" }?.1)
        #expect(news["title"] is NSNull)
    }

    @Test func favoritesGoToTopApps() throws {
        let main = mainContainer(output.sidebar)
        let topID = try #require((main["topAppsContainerIDs"] as? [Any])?[1] as? String)
        let items = Dictionary(uniqueKeysWithValues: pairs(main["items"] as? [Any] ?? []))
        let top = try #require(items[topID])
        let children = top["childrenIds"] as? [String] ?? []
        #expect(children.count == 1)
        #expect(((items[children[0]]?["data"] as? [String: Any])?["tab"] as? [String: Any])?["savedURL"] as? String == "https://github.com/")
    }

    @Test func validatorRejectsDanglingReferences() throws {
        var sidebar = output.sidebar
        var outer = sidebar["sidebar"] as! [String: Any]
        var containers = outer["containers"] as! [Any]
        var main = containers[1] as! [String: Any]
        var list = main["items"] as! [Any]
        var first = list[1] as! [String: Any]
        first["childrenIds"] = ["MISSING"]
        list[1] = first
        main["items"] = list
        containers[1] = main
        outer["containers"] = containers
        sidebar["sidebar"] = outer
        #expect(throws: ImportError.self) { try ArcSidebarValidator.validate(sidebar: sidebar, windows: output.windows) }
        var windows = output.windows
        windows["lastFocusedSpaceID"] = "NOPE"
        #expect(throws: ImportError.self) { try ArcSidebarValidator.validate(sidebar: output.sidebar, windows: windows) }
    }

    /// Compares structure with the files Arc itself wrote in the runtime test,
    /// when that artifact is available on this machine.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARC_UUID_TEST_DIR"] != nil))
    func structureMatchesRuntimeSample() throws {
        guard let dir = AcceptedArcShapes.runtimeSampleDirectory else { return }
        let sample = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("StorableSidebar.after-launch.json"))) as! [String: Any]
        let sampleWindows = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("StorableWindows.after-launch.json"))) as! [String: Any]
        #expect(Set(sample.keys) == Set(output.sidebar.keys))
        #expect(Set(sampleWindows.keys) == Set(output.windows.keys))
        let sampleMain = mainContainer(sample)
        #expect(Set(sampleMain.keys) == Set(mainContainer(output.sidebar).keys))
        let sampleItems = pairs(sampleMain["items"] as? [Any] ?? [])
        let sampleItemKeys = Set(sampleItems.flatMap { $0.1.keys })
        let sampleTabKeys = Set(sampleItems.compactMap { ($0.1["data"] as? [String: Any])?["tab"] as? [String: Any] }.flatMap(\.keys))
        let sampleSplitKeys = Set(sampleItems.compactMap { ($0.1["data"] as? [String: Any])?["splitView"] as? [String: Any] }.flatMap(\.keys))
        let sampleSpaceKeys = Set(pairs(sampleMain["spaces"] as? [Any] ?? []).flatMap { $0.1.keys })
        let sampleWindowKeys = Set((sampleWindows["windows"] as? [[String: Any]] ?? []).flatMap(\.keys))
        for (_, item) in pairs(mainContainer(output.sidebar)["items"] as? [Any] ?? []) {
            #expect(Set(item.keys) == sampleItemKeys)
            let data = item["data"] as? [String: Any] ?? [:]
            if let tab = data["tab"] as? [String: Any] { #expect(Set(tab.keys).isSubset(of: sampleTabKeys)) }
            if let split = data["splitView"] as? [String: Any] { #expect(Set(split.keys) == sampleSplitKeys) }
        }
        for (_, space) in pairs(mainContainer(output.sidebar)["spaces"] as? [Any] ?? []) {
            #expect(Set(space.keys) == sampleSpaceKeys)
        }
        for window in output.windows["windows"] as? [[String: Any]] ?? [] {
            #expect(Set(window.keys) == sampleWindowKeys)
        }
        #expect(NSDictionary(dictionary: sample["sidebarSyncState"] as! [String: Any]) == NSDictionary(dictionary: output.sidebar["sidebarSyncState"] as! [String: Any]))
        #expect(NSDictionary(dictionary: sample["firebaseSyncState"] as! [String: Any]) == NSDictionary(dictionary: output.sidebar["firebaseSyncState"] as! [String: Any]))
    }
}

struct ArcWriterTests {
    struct Fixture {
        let dir: TempDirectory
        let home: URL
        let paths: ArcWriter.Paths
        let secrets = MemorySecrets()
        let processes = FakeProcesses()

        init() throws {
            dir = try TempDirectory()
            home = dir.url.appendingPathComponent("home")
            paths = ArcWriter.Paths(home: home)
            let fm = FileManager.default
            try fm.createDirectory(at: paths.profile.appendingPathComponent("User Data/Default"), withIntermediateDirectories: true)
            try fm.createDirectory(at: paths.support, withIntermediateDirectories: true)
            try Data("old cookies".utf8).write(to: paths.profile.appendingPathComponent("User Data/Default/Cookies"))
            try Data(#"{"session":{"user":{"id":"local-uid"}}}"#.utf8).write(to: paths.profile.appendingPathComponent("StorableAuthState.json"))
            try Data(#"{"sidebar":{"containers":[{"global":{}},{"items":["X",{"originatingDevice":"11111111-2222-3333-4444-555555555555"}]}]}}"#.utf8)
                .write(to: paths.profile.appendingPathComponent("StorableSidebar.json"))
            try Data(#"{"uid":"local-uid"}"#.utf8).write(to: paths.support.appendingPathComponent("local-user.json"))
            secrets.items["Arc Safe Storage/Arc"] = Fake.oldArcSecret
        }

        func writer() -> ArcWriter {
            ArcWriter(paths: paths, secrets: secrets, processes: processes, log: ImportLog(path: nil), arcApp: nil, makeID: sequentialIDs())
        }

        func snapshot(withChromium: Bool = true) throws -> MigrationSnapshot {
            var snapshot = sampleSnapshot()
            if withChromium {
                let source = dir.url.appendingPathComponent("dia-default")
                try FileManager.default.createDirectory(at: source.appendingPathComponent("Network"), withIntermediateDirectories: true)
                try Data("dia bookmarks".utf8).write(to: source.appendingPathComponent("Bookmarks"))
                try Data("dia cookies".utf8).write(to: source.appendingPathComponent("Network/Cookies"))
                snapshot.profiles[0].chromium = ChromiumProfileData(directory: source.path, entries: ["Bookmarks", "Network"], encryption: DiaReader.safeStorage)
            }
            return snapshot
        }

        func work() throws -> URL {
            let url = paths.support.appendingPathComponent("import.test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
    }

    @Test func replacesProfileAndKeepsOldAside() throws {
        let f = try Fixture()
        let result = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        let fm = FileManager.default
        let profile = f.paths.profile
        #expect(try String(contentsOf: profile.appendingPathComponent("User Data/Default/Bookmarks"), encoding: .utf8) == "dia bookmarks")
        #expect(try String(contentsOf: profile.appendingPathComponent("User Data/Default/Network/Cookies"), encoding: .utf8) == "dia cookies")
        #expect(!fm.fileExists(atPath: profile.appendingPathComponent("User Data/Default/Cookies").path))
        #expect(fm.fileExists(atPath: profile.appendingPathComponent("User Data/First Run").path))
        #expect(try String(contentsOf: profile.appendingPathComponent("StorableAuthState.json"), encoding: .utf8).contains("local-uid"))
        #expect(try String(contentsOf: f.paths.support.appendingPathComponent("local-user.json"), encoding: .utf8) == #"{"uid":"local-uid"}"#)
        let sidebar = try String(contentsOf: profile.appendingPathComponent("StorableSidebar.json"), encoding: .utf8)
        #expect(sidebar.contains("11111111-2222-3333-4444-555555555555"))
        let aside = try #require(result.record.aside)
        #expect(URL(fileURLWithPath: aside).lastPathComponent.hasPrefix(ImportRecord.asidePrefix))
        #expect(try String(contentsOf: URL(fileURLWithPath: aside).appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
        #expect(f.secrets.items["Arc Safe Storage/Arc"] == Fake.safeStorageSecret)
        #expect(result.keychain == .updated)
        let record = try #require(ImportRecord.load(from: f.paths.record))
        #expect(record.state == .imported)
        #expect(record.spaceIDs == result.record.spaceIDs)
        #expect(record.spaceIDs.allSatisfy { sidebar.contains($0) })
        let attributes = try fm.attributesOfItem(atPath: profile.appendingPathComponent("StorableSidebar.json").path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    @Test func keychainFailureRestoresEverything() throws {
        let f = try Fixture()
        f.secrets.failReplace = true
        #expect(throws: ImportError.self) {
            _ = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        }
        #expect(try String(contentsOf: f.paths.profile.appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
        #expect(!FileManager.default.fileExists(atPath: f.paths.record.path))
        #expect(f.secrets.items["Arc Safe Storage/Arc"] == Fake.oldArcSecret)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: f.paths.support.path).filter { $0.hasPrefix(ImportRecord.asidePrefix) }
        #expect(leftovers.isEmpty)
    }

    @Test func refusesWhileArcRuns() throws {
        let f = try Fixture()
        f.processes.running[ArcWriter.appBundleName] = ["/Applications/Arc.app/Contents/MacOS/Arc"]
        #expect(throws: ImportError.targetRunning("/Applications/Arc.app/Contents/MacOS/Arc")) {
            _ = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        }
        #expect(FileManager.default.fileExists(atPath: f.paths.profile.appendingPathComponent("User Data/Default/Cookies").path))
    }

    @Test func secondImportKeepsTheOriginalAside() throws {
        let f = try Fixture()
        let first = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        let second = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        #expect(first.record.aside == second.record.aside)
        let asides = try FileManager.default.contentsOfDirectory(atPath: f.paths.support.path).filter { $0.hasPrefix(ImportRecord.asidePrefix) }
        #expect(asides.count == 1)
        #expect(try String(contentsOf: URL(fileURLWithPath: second.record.aside!).appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
    }

    @Test func interruptedSwapIsUndone() throws {
        let f = try Fixture()
        let aside = f.paths.support.appendingPathComponent(ImportRecord.asidePrefix + "2026-01-01-000000")
        try FileManager.default.moveItem(at: f.paths.profile, to: aside)
        try ImportRecord(source: "dia", state: .placing, aside: aside.path, profile: f.paths.profile.path, spaceIDs: [], importedAt: "x")
            .save(to: f.paths.record)
        #expect(try f.writer().recoverInterrupted())
        #expect(FileManager.default.fileExists(atPath: f.paths.profile.appendingPathComponent("User Data/Default/Cookies").path))
        #expect(!FileManager.default.fileExists(atPath: aside.path))
        #expect(!FileManager.default.fileExists(atPath: f.paths.record.path))
    }

    @Test func restoreAndRecoveryRefuseWhileArcRuns() throws {
        let f = try Fixture()
        _ = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        var record = try #require(ImportRecord.load(from: f.paths.record))
        f.processes.running[ArcWriter.appBundleName] = ["/Applications/Arc.app/Contents/MacOS/Arc"]
        #expect(throws: ImportError.self) { try f.writer().restore(record) }
        record.state = .placing
        try record.save(to: f.paths.record)
        #expect(throws: ImportError.self) { try f.writer().recoverInterrupted() }
        #expect(FileManager.default.fileExists(atPath: f.paths.profile.appendingPathComponent("User Data/Default/Bookmarks").path))
        #expect(FileManager.default.fileExists(atPath: try #require(record.aside)))
    }

    @Test func restoreAfterImportWarnsAboutTheKeychain() throws {
        let f = try Fixture()
        let result = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        #expect(result.record.keychainReplaced == true)
        let record = try #require(ImportRecord.load(from: f.paths.record))
        #expect(try f.writer().restore(record))
        #expect(try String(contentsOf: f.paths.profile.appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
    }

    @Test func failedReimportKeepsTheEarlierImport() throws {
        let f = try Fixture()
        let first = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        let sidebar = try String(contentsOf: f.paths.profile.appendingPathComponent("StorableSidebar.json"), encoding: .utf8)
        f.secrets.failReplace = true
        #expect(throws: ImportError.self) {
            _ = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        }
        #expect(try String(contentsOf: f.paths.profile.appendingPathComponent("StorableSidebar.json"), encoding: .utf8) == sidebar)
        let record = try #require(ImportRecord.load(from: f.paths.record))
        #expect(record == first.record)
        #expect(try String(contentsOf: URL(fileURLWithPath: try #require(record.aside)).appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
    }

    @Test func unrestorableFailureKeepsTheRecordForRecovery() throws {
        let f = try Fixture()
        let support = f.paths.support.path
        f.secrets.failReplace = true
        f.secrets.beforeReplace = { _ = chmod(support, 0o500) }
        defer { _ = chmod(support, 0o700) }
        let work = try f.work()
        var caught: ImportError?
        do {
            _ = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: work)
        } catch let error as ImportError {
            caught = error
        }
        guard case .restoreFailed = caught else {
            Issue.record("expected restoreFailed, got \(String(describing: caught))")
            return
        }
        #expect(caught?.exitCode == 6)
        _ = chmod(support, 0o700)
        let record = try #require(ImportRecord.load(from: f.paths.record))
        #expect(record.state == .placing)
        #expect(try f.writer().recoverInterrupted())
        #expect(try String(contentsOf: f.paths.profile.appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
    }

    @Test func staleWorkFoldersAreRemoved() throws {
        let f = try Fixture()
        let fm = FileManager.default
        let stale = f.paths.support.appendingPathComponent("import.AbC123")
        let current = f.paths.support.appendingPathComponent("import.Cur123")
        let target = f.dir.url.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: stale.appendingPathComponent("Arc/User Data"), withIntermediateDirectories: true)
        try fm.createDirectory(at: current, withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: f.paths.support.appendingPathComponent("import.link"), withDestinationURL: target)
        fm.createFile(atPath: f.paths.support.appendingPathComponent("import-run.lock").path, contents: Data())
        ArcWriter.removeStaleWorkFolders(paths: f.paths, except: current, log: ImportLog(path: nil))
        #expect(!fm.fileExists(atPath: stale.path))
        #expect(fm.fileExists(atPath: current.path))
        #expect(fm.fileExists(atPath: target.path))
        #expect(fm.fileExists(atPath: f.paths.support.appendingPathComponent("import-run.lock").path))
        #expect(fm.fileExists(atPath: f.paths.support.appendingPathComponent("local-user.json").path))
    }

    @Test func secondRunIsLockedOut() throws {
        let f = try Fixture()
        let lock = try ImportLock(support: f.paths.support)
        #expect(throws: ImportError.busy("another arc-alive-import is running")) { _ = try ImportLock(support: f.paths.support) }
        lock.release()
        _ = try ImportLock(support: f.paths.support)
    }

    @Test func emptySourceStillGetsOneSpace() throws {
        let f = try Fixture()
        var snapshot = try f.snapshot()
        snapshot.profiles[0].workspaces = []
        let result = try f.writer().write(snapshot, sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        #expect(result.record.spaceIDs.count == 1)
    }

    @Test func recoveryKeepsAProfileArcMadeAfterAKilledImport() throws {
        let f = try Fixture()
        let fm = FileManager.default
        let aside = f.paths.support.appendingPathComponent(ImportRecord.asidePrefix + "2026-01-01-000000")
        try fm.moveItem(at: f.paths.profile, to: aside)
        try fm.createDirectory(at: f.paths.profile.appendingPathComponent("User Data/Default"), withIntermediateDirectories: true)
        try Data("new history".utf8).write(to: f.paths.profile.appendingPathComponent("User Data/Default/History"))
        try ImportRecord(source: "dia", state: .placing, aside: aside.path, profile: f.paths.profile.path, spaceIDs: ["IMPORTED-SPACE"], importedAt: "x")
            .save(to: f.paths.record)
        #expect(try f.writer().recoverInterrupted())
        #expect(fm.fileExists(atPath: f.paths.profile.appendingPathComponent("User Data/Default/Cookies").path))
        let kept = try fm.contentsOfDirectory(atPath: f.paths.support.path).filter { $0.hasPrefix("Arc profile replaced by restore ") }
        #expect(kept.count == 1)
        #expect(try String(contentsOf: f.paths.support.appendingPathComponent(kept[0]).appendingPathComponent("User Data/Default/History"), encoding: .utf8) == "new history")
    }

    @Test func recoveryWithoutAsideKeepsAProfileThatIsNotTheImport() throws {
        let f = try Fixture()
        try ImportRecord(source: "dia", state: .placing, aside: nil, profile: f.paths.profile.path, spaceIDs: ["IMPORTED-SPACE"], importedAt: "x")
            .save(to: f.paths.record)
        #expect(try f.writer().recoverInterrupted())
        #expect(FileManager.default.fileExists(atPath: f.paths.profile.appendingPathComponent("User Data/Default/Cookies").path))
        #expect(!FileManager.default.fileExists(atPath: f.paths.record.path))
    }

    @Test func freshArcProfileHasNoAside() throws {
        let f = try Fixture()
        try FileManager.default.removeItem(at: f.paths.profile)
        f.secrets.items.removeValue(forKey: "Arc Safe Storage/Arc")
        let result = try f.writer().write(try f.snapshot(), sourceSecret: Fake.safeStorageSecret, workDirectory: try f.work())
        #expect(result.record.aside == nil)
        #expect(result.keychain == .created)
        #expect(FileManager.default.fileExists(atPath: f.paths.profile.appendingPathComponent("StorableSidebar.json").path))
    }
}
