import Darwin
import Foundation
import Testing
@testable import ArcAliveUpdater

private let keptPaths = [
    "StorableSidebar.json",
    "StorableArchiveItems.json",
    "ArchiveItemsFaviconCache/a.png",
    "Captures/shot.png",
    "User Data/Local State",
    "User Data/Safe Browsing/list",
    "User Data/Default/Preferences",
    "User Data/Default/Secure Preferences",
    "User Data/Default/Cookies",
    "User Data/Default/History",
    "User Data/Default/Login Data",
    "User Data/Default/Web Data",
    "User Data/Default/Network/Cookies",
    "User Data/Default/Local Storage/leveldb/000003.log",
    "User Data/Default/Session Storage/000003.log",
    "User Data/Default/Sessions/Session_1",
    "User Data/Default/IndexedDB/https_example.com_0.indexeddb.leveldb/000003.log",
    "User Data/Default/IndexedDB/Cache/decoy",
    "User Data/Default/File System/018/p/00/00000000",
    "User Data/Default/File System/018/CacheStorage/decoy",
    "User Data/Default/Extensions/abc/1.0_0/manifest.json",
    "User Data/Default/Local Extension Settings/abc/000003.log",
    "User Data/Default/Extension State/000003.log",
    "User Data/Default/Service Worker/Database/000003.log",
    "User Data/Default/Service Worker/ScriptCache/index",
    "User Data/Default/WebStorage/1320/IndexedDB/indexeddb.leveldb/000003.log",
    "User Data/Default/WebStorage/QuotaManager",
    "User Data/Default/GCM Store/000003.log",
    "User Data/Default/Platform Notifications/000003.log",
    "User Data/Profile 1/Preferences",
    "User Data/Profile 1/IndexedDB/x/000003.log",
]

private let skippedPaths = [
    "User Data/GrShaderCache/data_0",
    "User Data/ShaderCache/data_0",
    "User Data/GraphiteDawnCache/data_0",
    "User Data/GPUPersistentCache/data_0",
    "User Data/component_crx_cache/abc",
    "User Data/extensions_crx_cache/abc",
    "User Data/Crashpad/completed/report",
    "User Data/BrowserMetrics/metrics.pma",
    "User Data/BrowserMetrics-spare.pma",
    "User Data/OptGuidePredictionModels/model",
    "User Data/optimization_guide_model_store/model",
    "User Data/Default/Cache/Cache_Data/f_000001",
    "User Data/Default/Code Cache/js/index",
    "User Data/Default/GPUCache/data_0",
    "User Data/Default/DawnCache/data_0",
    "User Data/Default/DawnGraphiteCache/data_0",
    "User Data/Default/DawnWebGPUCache/data_0",
    "User Data/Default/Service Worker/CacheStorage/origin/index.txt",
    "User Data/Default/Shared Dictionary/cache/index",
    "User Data/Default/Shared Dictionary/db",
    "User Data/Default/blob_storage/uuid/1",
    "User Data/Default/optimization_guide_hint_cache_store/LOG",
    "User Data/Default/WebStorage/1320/CacheStorage/index.txt",
    "User Data/Profile 1/Code Cache/wasm/index",
    "User Data/Profile 1/Service Worker/CacheStorage/origin/index.txt",
]

private func write(_ relative: String, under root: URL, contents: String? = nil) throws {
    let url = root.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((contents ?? relative).utf8).write(to: url)
}

private func populateProfile(_ profile: URL) throws {
    for path in keptPaths + skippedPaths {
        try write(path, under: profile)
    }
}

@Suite(.serialized) struct ProfileBackupScopeTests {
    @Test
    func skippedPathsCoverOnlyRegenerableData() throws {
        let root = try makeTempDirectory("backup-scope-paths")
        try populateProfile(root)
        let skipped = ProfileBackupScope.skippedPaths(under: root)
        for path in skippedPaths {
            requireTrue(skipped.contains { path == $0 || path.hasPrefix($0 + "/") }, "not skipped: \(path)")
        }
        for path in keptPaths {
            requireTrue(!skipped.contains { path == $0 || path.hasPrefix($0 + "/") }, "skipped user data: \(path)")
        }
        requireTrue(!skipped.contains("User Data/Default/Service Worker"))
        requireTrue(!skipped.contains("User Data/Default/Service Worker/ScriptCache"))
    }

    @Test
    func copierKeepsUserDataMetadataAndLinksAndLeavesCachesOut() throws {
        let root = try makeTempDirectory("backup-scope-copy")
        let profile = root.appendingPathComponent("Profile", isDirectory: true)
        try populateProfile(profile)
        let defaultProfile = profile.appendingPathComponent("User Data/Default")
        try FileManager.default.createSymbolicLink(atPath: defaultProfile.appendingPathComponent("profile-link").path, withDestinationPath: "Web Data")
        let preferences = defaultProfile.appendingPathComponent("Preferences").path
        requireEqual(setxattr(preferences, "net.arc-alive.test", "kept", 4, 0, 0), 0)
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o700, .modificationDate: oldDate], ofItemAtPath: defaultProfile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preferences)

        let destination = root.appendingPathComponent("Backup", isDirectory: true)
        let result = try ProfileTreeCopier(skipping: ProfileBackupScope.skippedPaths(under: profile)).copy(from: profile, to: destination)
        requireTrue(result.skippedEntries > 0)
        for path in keptPaths {
            try requireFileString(destination.appendingPathComponent(path), path)
        }
        for path in skippedPaths {
            requireTrue(!FileManager.default.fileExists(atPath: destination.appendingPathComponent(path).path), "copied cache: \(path)")
        }
        requireTrue(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("User Data/Default/Code Cache").path))
        requireTrue(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("User Data/Default/WebStorage/1320/CacheStorage").path))
        requireTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("User Data/Default/Service Worker/ScriptCache/index").path))

        let copiedDefault = destination.appendingPathComponent("User Data/Default")
        let copiedLink = try FileManager.default.destinationOfSymbolicLink(atPath: copiedDefault.appendingPathComponent("profile-link").path)
        requireEqual(copiedLink, "Web Data")
        let attributes = try FileManager.default.attributesOfItem(atPath: copiedDefault.path)
        requireEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        requireEqual(attributes[.modificationDate] as? Date, oldDate)
        let copiedPreferences = copiedDefault.appendingPathComponent("Preferences").path
        let preferencesAttributes = try FileManager.default.attributesOfItem(atPath: copiedPreferences)
        requireEqual((preferencesAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        var buffer = [UInt8](repeating: 0, count: 16)
        let length = getxattr(copiedPreferences, "net.arc-alive.test", &buffer, buffer.count, 0, 0)
        requireEqual(length, 4)
        requireEqual(String(decoding: buffer.prefix(4), as: UTF8.self), "kept")

        let originalSize = try FileUtilities.directorySize(at: profile)
        let keptSize = try ProfileTreeCopier(skipping: ProfileBackupScope.skippedPaths(under: profile)).size(of: profile)
        let copiedSize = try FileUtilities.directorySize(at: destination)
        requireEqual(keptSize, copiedSize)
        requireTrue(keptSize < originalSize)
    }

    @Test
    func copierWithoutSkipsCopiesEverything() throws {
        let root = try makeTempDirectory("backup-scope-full")
        let source = root.appendingPathComponent("Source", isDirectory: true)
        try populateProfile(source)
        let destination = root.appendingPathComponent("Copy", isDirectory: true)
        try ProfileTreeCopier(skipping: []).copy(from: source, to: destination)
        for path in keptPaths + skippedPaths {
            try requireFileString(destination.appendingPathComponent(path), path)
        }
    }

    @Test
    func engineCacheDirectoryFollowsTheProfileName() {
        requireEqual(
            UserStateStore.engineCacheDirectory(forProfile: URL(fileURLWithPath: "/Users/someone/Library/Application Support/Arc", isDirectory: true))?.path,
            "/Users/someone/Library/Caches/Arc"
        )
        requireEqual(UserStateStore.engineCacheDirectory(forProfile: URL(fileURLWithPath: "/tmp/fixture/Profile", isDirectory: true)), nil)
        let options = LifecycleOptions(profileDirectory: URL(fileURLWithPath: "/tmp/fixture/Profile", isDirectory: true))
        requireEqual(options.engineCacheDirectory, nil)
    }

    @Test
    func backupLeavesCachesOutAndRollbackRestoresWithoutStaleCaches() throws {
        let fixture = try makeLifecycleFixture(name: "u5-backup-scope-rollback")
        try populateProfile(fixture.profile)
        let engineCaches = fixture.root.appendingPathComponent("Engine Caches", isDirectory: true)
        try write("User Data/Default/Cache/Cache_Data/index", under: engineCaches, contents: "old-cache")
        try write("User Data/Default/Code Cache/js/index", under: engineCaches, contents: "old-code-cache")
        try write("EaselImagesCache/image", under: engineCaches)

        try stageGenerationTwo(fixture: fixture)
        let lifecycle = fixture.lifecycle()
        lifecycle.options.engineCacheDirectory = engineCaches
        let activation = try lifecycle.activate()
        requireEqual(activation.result, "activated")
        let log = fixture.root.appendingPathComponent("update.log")
        lifecycle.options.logger = UpdateLogger(file: log)
        let backup = try lifecycle.backupProfile()
        requireEqual(backup.result, "created")
        let backupURL = URL(fileURLWithPath: try XCTUnwrapWithIssue(backup.backupPath), isDirectory: true)
        for path in keptPaths {
            try requireFileString(backupURL.appendingPathComponent(path), path)
        }
        for path in skippedPaths {
            requireTrue(!FileManager.default.fileExists(atPath: backupURL.appendingPathComponent(path).path), "backed up cache: \(path)")
        }
        let logText = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        requireTrue(logText.contains("profile_backup_created"))
        requireTrue(logText.contains("milliseconds="))

        let defaultProfile = fixture.profile.appendingPathComponent("User Data/Default")
        try Data("migrated".utf8).write(to: defaultProfile.appendingPathComponent("Preferences"), options: .atomic)
        try write("User Data/Default/Code Cache/js/new-format", under: fixture.profile)
        try write("User Data/Default/Service Worker/CacheStorage/origin/new-format", under: fixture.profile)
        try write("User Data/GraphiteDawnCache/new-format", under: fixture.profile)
        try write("User Data/Default/Cache/Cache_Data/index", under: engineCaches, contents: "new-cache")

        let output = try lifecycle.rollback()
        requireEqual(output.result, "rolled_back")
        for path in keptPaths {
            try requireFileString(fixture.profile.appendingPathComponent(path), path)
        }
        for path in skippedPaths + ["User Data/Default/Code Cache", "User Data/Default/Service Worker/CacheStorage", "User Data/GraphiteDawnCache"] {
            requireTrue(!FileManager.default.fileExists(atPath: fixture.profile.appendingPathComponent(path).path), "stale cache after restore: \(path)")
        }
        requireTrue(!FileManager.default.fileExists(atPath: engineCaches.appendingPathComponent("User Data/Default/Cache").path))
        requireTrue(!FileManager.default.fileExists(atPath: engineCaches.appendingPathComponent("User Data/Default/Code Cache").path))
        requireTrue(FileManager.default.fileExists(atPath: engineCaches.appendingPathComponent("EaselImagesCache/image").path))
        requireTrue(!FileManager.default.fileExists(atPath: backupURL.path))
        let userState = try UserStateStore.load(from: fixture.userStateFile)
        requireEqual(userState.profileBackup, nil)
        requireEqual(userState.profileRestore, nil)
    }

    @Test
    func lowSpacePreflightCountsOnlyWhatTheBackupCopies() throws {
        let fixture = try makeLifecycleFixture(name: "u5-backup-scope-space")
        let cache = fixture.profile.appendingPathComponent("User Data/Default/Service Worker/CacheStorage/origin/blob")
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 8 * 1024 * 1024).write(to: cache)
        try stageGenerationTwo(fixture: fixture)
        let kept = try ProfileTreeCopier(skipping: ProfileBackupScope.skippedPaths(under: fixture.profile)).size(of: fixture.profile)
        let lifecycle = UpdateLifecycle(storeRoot: fixture.store, options: LifecycleOptions(
            profileDirectory: fixture.profile,
            userStateFile: fixture.userStateFile,
            backupRoot: fixture.backupRoot,
            cloneSupported: { _ in false },
            availableCapacity: { _ in kept + 64 * 1024 * 1024 + 1024 }
        ))
        let activation = try lifecycle.activate()
        requireEqual(activation.result, "activated")
        let backup = try lifecycle.backupProfile()
        requireEqual(backup.result, "created")
    }
}
