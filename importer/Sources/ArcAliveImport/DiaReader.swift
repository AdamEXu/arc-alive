import CoreServices
import Foundation

/// Reader for Dia (company.thebrowser.dia). Requires Dia and its helpers to be
/// quit. Reads "Dia Safe Storage" once, derives each database key in memory,
/// and opens only private copies of the databases.
public final class DiaReader: SourceReader {
    public static let browserID = "dia"
    public static let bundleIdentifier = "company.thebrowser.dia"
    public static let safeStorage = EncryptionRequirement(keychainService: "Dia Safe Storage", keychainAccount: "Dia")

    public struct Options {
        public var home: URL
        public var appPath: URL?
        public var workDirectory: URL
        /// Tests supply their own label key instead of scanning an app.
        public var labelKeyOverride: Data?

        public init(home: URL, appPath: URL? = nil, workDirectory: URL, labelKeyOverride: Data? = nil) {
            self.home = home
            self.appPath = appPath
            self.workDirectory = workDirectory
            self.labelKeyOverride = labelKeyOverride
        }
    }

    private let options: Options
    private let secrets: SecretStore
    private let log: ImportLog
    /// Holds the Safe Storage secret between `read` and the Arc writer.
    public private(set) var sourceSecret: Data?

    public init(options: Options, secrets: SecretStore, log: ImportLog) {
        self.options = options
        self.secrets = secrets
        self.log = log
    }

    deinit {
        if sourceSecret != nil { KeyDerivation.wipe(&sourceSecret!) }
    }

    public var displayName: String { "Dia" }

    public static func dataRoot(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Dia/User Data")
    }

    public static func isInstalled(home: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dataRoot(home: home).path) || locateApp(home: home) != nil
    }

    public static func locateApp(home: URL) -> URL? {
        let fm = FileManager.default
        for candidate in ["/Applications/Dia.app", home.appendingPathComponent("Applications/Dia.app").path] {
            if fm.fileExists(atPath: candidate + "/Contents/Info.plist") { return URL(fileURLWithPath: candidate) }
        }
        if let urls = LSCopyApplicationURLsForBundleIdentifier(bundleIdentifier as CFString, nil)?.takeRetainedValue() as? [URL] {
            return urls.first { fm.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }
        }
        return nil
    }

    public func runningProcessMarker() -> String { "/Dia.app/Contents/" }

    public func read() throws -> MigrationSnapshot {
        let root = Self.dataRoot(home: options.home)
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw ImportError.sourceMissing("no Dia data at \(root.path)")
        }
        let app = options.appPath.map { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? Self.locateApp(home: options.home)
        let version = app.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String }
        let engine = (try? String(contentsOf: root.appendingPathComponent("Last Version"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        log.log("Dia \(version ?? "unknown version") at \(app?.path ?? "no app found"), engine \(engine ?? "unknown"), data \(root.path)")

        var skipped: [SkippedItem] = []
        let state = try ChromiumLocalState(root: root)
        let profileDirectories = state.profileOrder
        log.log("Dia profiles in order: \(profileDirectories.map { "\($0) (\(state.names[$0] ?? "unnamed"))" }.joined(separator: ", "))")

        var eligible: [String] = []
        for directory in profileDirectories {
            let name = state.names[directory] ?? directory
            if Self.isTemporaryProfile(name: name) {
                skipped.append(SkippedItem(kind: .temporaryProfile, profile: name, detail: "profile directory \(directory)"))
                continue
            }
            eligible.append(directory)
        }
        guard !eligible.isEmpty else { throw ImportError.sourceMissing("Dia has no browsing profile") }

        var secret = try secrets.readSecret(service: Self.safeStorage.keychainService, account: Self.safeStorage.keychainAccount)
        sourceSecret = secret
        var rootKey = try KeyDerivation.oscryptKey(safeStorageSecret: secret)
        KeyDerivation.wipe(&secret)
        defer { KeyDerivation.wipe(&rootKey) }

        var labelKey: Data?
        defer { if labelKey != nil { KeyDerivation.wipe(&labelKey!) } }
        var profiles: [BrowsingProfile] = []
        for directory in eligible {
            let name = state.names[directory] ?? directory
            let profileURL = root.appendingPathComponent(directory)
            var workspaces: [Workspace] = []
            let tabsDB = profileURL.appendingPathComponent("tabs.db")
            if FileManager.default.fileExists(atPath: tabsDB.path) {
                let copy = try copyDatabase(tabsDB, profile: directory)
                let label = KeyDerivation.databaseLabel(scope: .profile(directory), fileName: "tabs.db")
                if labelKey == nil {
                    labelKey = try findLabelKey(app: app, rootKey: rootKey, label: label, database: copy)
                }
                var key = try KeyDerivation.databaseKey(rootKey: rootKey, label: label, labelKey: labelKey!)
                var raw = KeyDerivation.sqlcipherRawKey(key)
                KeyDerivation.wipe(&key)
                let db = try SQLCipherDatabase(path: copy.path, rawKey: raw)
                KeyDerivation.wipe(&raw)
                let result = try DiaTabStoreMapper(profileID: directory, profileName: name).map(db)
                db.close()
                workspaces = result.workspaces
                skipped += result.skipped
                log.log("profile \(directory): \(workspaces.count) spaces, \(workspaces.reduce(0) { $0 + $1.pinned.tabCount + $1.unpinned.tabCount + $1.favorites.tabCount }) tabs")
            } else {
                log.log("profile \(directory) has no tabs.db")
            }
            let entries = ChromiumProfileFiles.entries(in: profileURL)
            profiles.append(BrowsingProfile(
                id: directory,
                displayName: name,
                workspaces: workspaces,
                chromium: entries.isEmpty ? nil : ChromiumProfileData(directory: profileURL.path, entries: entries, encryption: Self.safeStorage)))
        }

        if FileManager.default.fileExists(atPath: root.appendingPathComponent("external_link_rules.db").path) {
            skipped.append(SkippedItem(kind: .linkRules, detail: "Dia link rules are not imported"))
        }
        for profile in profiles where FileManager.default.fileExists(atPath: URL(fileURLWithPath: profile.chromium?.directory ?? "/nonexistent").appendingPathComponent("assistant.db").path) {
            skipped.append(SkippedItem(kind: .chat, profile: profile.displayName, detail: "Dia chat history is not imported"))
        }

        return MigrationSnapshot(
            source: SourceInfo(browserID: Self.browserID, displayName: "Dia", version: version, appPath: app?.path, profileRoot: root.path),
            profiles: profiles,
            skipped: skipped)
    }

    static func isTemporaryProfile(name: String) -> Bool {
        name.hasPrefix("Embedded_SSO") || name.hasSuffix("_Temp")
    }

    /// Copies the database with its WAL and shared-memory files together, so
    /// the copy holds every committed transaction.
    private func copyDatabase(_ database: URL, profile: String) throws -> URL {
        let fm = FileManager.default
        let target = options.workDirectory.appendingPathComponent("dia-\(profile.replacingOccurrences(of: "/", with: "_"))", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: database.path + suffix)
            let destination = target.appendingPathComponent(database.lastPathComponent + suffix)
            try? fm.removeItem(at: destination)
            if fm.fileExists(atPath: source.path) {
                try fm.copyItem(at: source, to: destination)
            }
        }
        return target.appendingPathComponent(database.lastPathComponent)
    }

    private func findLabelKey(app: URL?, rootKey: Data, label: String, database: URL) throws -> Data {
        if let override = options.labelKeyOverride {
            guard opens(database, rootKey: rootKey, label: label, labelKey: override) else { throw ImportError.wrongKey(database.path) }
            return override
        }
        guard let app else { throw ImportError.labelKeyNotFound("Dia.app was not found") }
        var tried = 0
        for binary in LabelKeyScanner.binaries(in: app) {
            for candidate in LabelKeyScanner.candidates(in: binary) {
                tried += 1
                if opens(database, rootKey: rootKey, label: label, labelKey: candidate) {
                    log.log("database key source found in \(binary.lastPathComponent) after \(tried) candidates")
                    return candidate
                }
            }
        }
        throw ImportError.labelKeyNotFound("no candidate among \(tried) in \(app.path) opens tabs.db")
    }

    private func opens(_ database: URL, rootKey: Data, label: String, labelKey: Data) -> Bool {
        guard var key = try? KeyDerivation.databaseKey(rootKey: rootKey, label: label, labelKey: labelKey) else { return false }
        var raw = KeyDerivation.sqlcipherRawKey(key)
        defer {
            KeyDerivation.wipe(&key)
            KeyDerivation.wipe(&raw)
        }
        guard let db = try? SQLCipherDatabase(path: database.path, rawKey: raw) else { return false }
        db.close()
        return true
    }
}

/// `User Data/Local State`: profile names, order and deleted directories.
struct ChromiumLocalState {
    var names: [String: String] = [:]
    var profileOrder: [String] = []

    init(root: URL) throws {
        let fm = FileManager.default
        var json: [String: Any] = [:]
        if let data = fm.contents(atPath: root.appendingPathComponent("Local State").path),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = object
        }
        let profile = json["profile"] as? [String: Any] ?? [:]
        let cache = profile["info_cache"] as? [String: Any] ?? [:]
        for (directory, info) in cache {
            if let name = (info as? [String: Any])?["name"] as? String { names[directory] = name }
        }
        let deleted = Set(profile["profile_basenames_deleted"] as? [String] ?? [])
        func usable(_ directory: String) -> Bool {
            !deleted.contains(directory) && !directory.contains("/") && directory != ".." &&
                fm.fileExists(atPath: root.appendingPathComponent(directory).appendingPathComponent("Preferences").path)
        }
        var order = (profile["profiles_order"] as? [String] ?? []).filter(usable)
        for directory in cache.keys.sorted() where !order.contains(directory) && usable(directory) {
            order.append(directory)
        }
        if order.isEmpty, usable("Default") { order = ["Default"] }
        profileOrder = order
    }
}

/// The parts of a Chromium profile directory that make up browsing data.
public enum ChromiumProfileFiles {
    static let excludedNames: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache",
        "GrShaderCache", "ShaderCache", "Shared Dictionary", "Sessions", "Session Storage", "Current Session",
        "Current Tabs", "Last Session", "Last Tabs", "LOCK", "LOG", "LOG.old", "SingletonLock", "SingletonSocket",
        "SingletonCookie", "BrowserMetrics", "Crashpad", ".DS_Store"
    ]
    static let excludedSuffixes = [".db", ".db-wal", ".db-shm", ".db-journal", ".tmp"]

    public static func entries(in profile: URL) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: profile.path) else { return [] }
        return names.filter { name in
            !excludedNames.contains(name) && !excludedSuffixes.contains(where: { name.hasSuffix($0) })
        }.sorted()
    }
}
