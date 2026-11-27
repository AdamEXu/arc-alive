import Foundation

/// Replaces the user's Arc data with a snapshot. The new profile is built
/// completely next to the old one, the old profile is renamed aside, the new
/// one renamed into place, and only then is "Arc Safe Storage" given the
/// source browser's secret. Any failure before that last step puts the old
/// profile back unchanged.
public final class ArcWriter {
    public static let safeStorage = EncryptionRequirement(keychainService: "Arc Safe Storage", keychainAccount: "Arc")
    public static let appBundleName = "Arc.app"
    public static let carriedFiles = ["StorableAuthState.json"]

    public struct Paths {
        public var profile: URL
        public var support: URL

        public init(home: URL) {
            profile = home.appendingPathComponent("Library/Application Support/Arc")
            support = home.appendingPathComponent("Library/Application Support/Arc Alive")
        }

        public var record: URL { support.appendingPathComponent(ImportRecord.fileName) }
    }

    public struct Result {
        public var record: ImportRecord
        public var keychain: SecretReplacement
        public var itemCount: Int
        public var copiedProfile: String?
        public var skipped: [SkippedItem]
    }

    private let paths: Paths
    private let secrets: SecretStore
    private let processes: ProcessChecker
    private let log: ImportLog
    private let arcApp: String?
    private let makeID: () -> String
    private let now: () -> Date

    public init(paths: Paths, secrets: SecretStore, processes: ProcessChecker, log: ImportLog, arcApp: String?,
                makeID: @escaping () -> String = { UUID().uuidString }, now: @escaping () -> Date = Date.init) {
        self.paths = paths
        self.secrets = secrets
        self.processes = processes
        self.log = log
        self.arcApp = arcApp
        self.makeID = makeID
        self.now = now
    }

    /// Undoes a swap that a killed run left half done.
    @discardableResult
    public func recoverInterrupted() throws -> Bool {
        guard let record = ImportRecord.load(from: paths.record), record.state == .placing else { return false }
        try ensureArcQuit()
        log.log("previous import was interrupted; putting the earlier Arc profile back")
        try putBack(record)
        return true
    }

    /// Removes `import.*` work folders that killed runs left in the support
    /// folder. They hold only copies of source data; call it with the run lock held.
    public static func removeStaleWorkFolders(paths: Paths, except current: URL?, log: ImportLog) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: paths.support.path)) ?? [] where name.hasPrefix("import.") {
            let url = paths.support.appendingPathComponent(name)
            if let current, url.standardizedFileURL.path == current.standardizedFileURL.path { continue }
            guard (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory else { continue }
            if (try? fm.removeItem(at: url)) != nil { log.log("removed \(name), left by an interrupted import") }
        }
    }

    public func write(_ snapshot: MigrationSnapshot, sourceSecret: Data, workDirectory: URL) throws -> Result {
        let fm = FileManager.default
        try ensureArcQuit()
        try recoverInterrupted()

        var snapshot = snapshot
        if snapshot.workspaceCount == 0, let first = snapshot.profiles.first {
            snapshot.profiles[0].workspaces = [Workspace(sourceID: "\(first.id)-default", title: first.displayName)]
            log.log("no spaces found; Arc gets one empty space")
        }

        let deviceID = existingDeviceID() ?? makeID()
        let output = ArcSidebarBuilder(makeID: makeID, now: now(), deviceID: deviceID).build(snapshot)
        try ArcSidebarValidator.validate(sidebar: output.sidebar, windows: output.windows)
        log.log("generated \(output.spaceIDs.count) spaces and \(output.itemCount) sidebar items")

        let staged = workDirectory.appendingPathComponent("Arc", isDirectory: true)
        try? fm.removeItem(at: staged)
        try fm.createDirectory(at: staged.appendingPathComponent("User Data"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writeJSON(output.sidebar, to: staged.appendingPathComponent("StorableSidebar.json"))
        try writeJSON(output.windows, to: staged.appendingPathComponent("StorableWindows.json"))
        for name in Self.carriedFiles {
            let old = paths.profile.appendingPathComponent(name)
            if fm.fileExists(atPath: old.path) {
                try fm.copyItem(at: old, to: staged.appendingPathComponent(name))
                log.log("kept \(name) from the current Arc profile")
            }
        }

        var copiedProfile: String?
        var skipped: [SkippedItem] = []
        for profile in snapshot.profiles {
            guard let chromium = profile.chromium else { continue }
            if copiedProfile == nil {
                try copyChromiumProfile(chromium, to: staged.appendingPathComponent("User Data/Default"))
                copiedProfile = profile.id
                log.log("copied \(chromium.entries.count) entries of \(snapshot.source.displayName) profile \(profile.id) into Arc's Default profile")
            } else {
                skipped.append(SkippedItem(kind: .profileData, profile: profile.displayName,
                                           detail: "Arc gets one browsing profile; \(profile.id) keeps its tabs in its own spaces"))
            }
        }
        fm.createFile(atPath: staged.appendingPathComponent("User Data/First Run").path, contents: Data())
        try verifyStaged(staged, spaceIDs: output.spaceIDs)

        var record = ImportRecord(source: snapshot.source.browserID, state: .placing, aside: nil, profile: paths.profile.path,
                                  spaceIDs: output.spaceIDs, importedAt: ISO8601DateFormatter().string(from: now()))
        let previous = ImportRecord.load(from: paths.record)
        let discard = workDirectory.appendingPathComponent("discarded", isDirectory: true)
        var earlierImport: ImportRecord?
        if let previous, previous.state == .imported, let aside = previous.aside, fm.fileExists(atPath: aside) {
            record.aside = aside
            record.keychainReplaced = previous.keychainReplaced
            try record.save(to: paths.record)
            if fm.fileExists(atPath: paths.profile.path) {
                try move(paths.profile, to: discard)
                earlierImport = previous
                log.log("an earlier import was not opened yet; replacing it and keeping the original Arc profile aside")
            }
        } else if fm.fileExists(atPath: paths.profile.path) {
            let aside = uniquePath()
            record.aside = aside.path
            try record.save(to: paths.record)
            try move(paths.profile, to: aside)
            log.log("moved the current Arc profile aside to \(aside.path)")
        } else {
            try record.save(to: paths.record)
        }

        let keychain: SecretReplacement
        do {
            try move(staged, to: paths.profile)
            var pending = record
            pending.keychainReplaced = true
            try pending.save(to: paths.record)
            keychain = try secrets.replaceSecret(service: Self.safeStorage.keychainService, account: Self.safeStorage.keychainAccount,
                                                 secret: sourceSecret, trustedApps: arcApp.map { [$0] } ?? [])
        } catch {
            log.log("import failed after moving profiles (\(error)); restoring")
            do {
                if let earlierImport {
                    try putBack(earlierImport: earlierImport, from: discard)
                } else {
                    try putBack(record)
                }
            } catch let restoreError {
                log.log("putting the earlier Arc profile back failed: \(restoreError)")
                throw ImportError.restoreFailed("\(restoreError)")
            }
            try? fm.removeItem(at: discard)
            throw error
        }
        log.log("\"Arc Safe Storage\" \(keychain.rawValue) with the \(snapshot.source.displayName) key")
        record.keychainReplaced = true
        record.state = .imported
        try record.save(to: paths.record)
        try? fm.removeItem(at: discard)
        return Result(record: record, keychain: keychain, itemCount: output.itemCount, copiedProfile: copiedProfile, skipped: skipped)
    }

    /// Puts the profile recorded as aside back in place and forgets the
    /// import. Returns true when "Arc Safe Storage" may already hold the
    /// source browser's secret, so logins and cookies saved in the restored
    /// profile no longer decrypt.
    @discardableResult
    public func restore(_ record: ImportRecord) throws -> Bool {
        try ensureArcQuit()
        try putBack(record)
        return record.keychainReplaced == true
    }

    private func ensureArcQuit() throws {
        let running = processes.running(app: Self.appBundleName)
        guard running.isEmpty else { throw ImportError.targetRunning(running.joined(separator: ", ")) }
    }

    /// A failed re-import puts back the earlier import it replaced, not the
    /// original Arc profile, so the profile is as it was before this run.
    private func putBack(earlierImport: ImportRecord, from discard: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.profile.path) {
            let failed = paths.support.appendingPathComponent("import-failed.\(UUID().uuidString)")
            try move(paths.profile, to: failed)
            try? fm.removeItem(at: failed)
        }
        try move(discard, to: paths.profile)
        try earlierImport.save(to: paths.record)
        log.log("put the earlier import back")
    }

    private func putBack(_ record: ImportRecord) throws {
        let fm = FileManager.default
        let aside = record.aside.flatMap { fm.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil }
        if fm.fileExists(atPath: paths.profile.path), aside != nil || (record.aside == nil && record.state == .placing) {
            if holdsImport(record) {
                let failed = paths.support.appendingPathComponent("import-failed.\(UUID().uuidString)")
                try move(paths.profile, to: failed)
                try? fm.removeItem(at: failed)
                log.log("removed the imported Arc profile")
            } else if aside != nil {
                // Arc was opened after a killed import and made a new profile; it is the user's.
                let kept = uniquePath(prefix: "Arc profile replaced by restore ")
                try move(paths.profile, to: kept)
                log.log("kept the Arc profile made since the import at \(kept.path)")
            }
        }
        if let aside {
            try move(aside, to: paths.profile)
            log.log("restored the Arc profile from \(aside.path)")
        }
        if record.keychainReplaced == true {
            log.log("\"Arc Safe Storage\" may hold the \(record.source) key, so logins and cookies saved in the restored profile may not decrypt")
        }
        try? fm.removeItem(at: paths.record)
    }

    private func holdsImport(_ record: ImportRecord) -> Bool {
        guard !record.spaceIDs.isEmpty,
              let sidebar = try? String(contentsOf: paths.profile.appendingPathComponent("StorableSidebar.json"), encoding: .utf8) else { return false }
        return record.spaceIDs.contains { sidebar.contains($0) }
    }

    private func copyChromiumProfile(_ chromium: ChromiumProfileData, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let source = URL(fileURLWithPath: chromium.directory)
        for entry in chromium.entries {
            let from = source.appendingPathComponent(entry)
            guard fm.fileExists(atPath: from.path) || (try? fm.destinationOfSymbolicLink(atPath: from.path)) != nil else { continue }
            do {
                try fm.copyItem(at: from, to: destination.appendingPathComponent(entry))
            } catch {
                throw ImportError.fileSystem("copying \(entry): \(error.localizedDescription)")
            }
        }
    }

    private func verifyStaged(_ staged: URL, spaceIDs: [String]) throws {
        for name in ["StorableSidebar.json", "StorableWindows.json"] {
            guard let data = FileManager.default.contents(atPath: staged.appendingPathComponent(name).path),
                  (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
                throw ImportError.validation("\(name) did not read back")
            }
        }
        let sidebar = try String(contentsOf: staged.appendingPathComponent("StorableSidebar.json"), encoding: .utf8)
        for id in spaceIDs where !sidebar.contains(id) {
            throw ImportError.validation("space \(id) missing after writing")
        }
    }

    private func existingDeviceID() -> String? {
        guard let data = FileManager.default.contents(atPath: paths.profile.appendingPathComponent("StorableSidebar.json").path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let containers = (json["sidebar"] as? [String: Any])?["containers"] as? [Any] else { return nil }
        for case let container as [String: Any] in containers {
            for case let item as [String: Any] in container["items"] as? [Any] ?? [] {
                if let device = item["originatingDevice"] as? String, UUID(uuidString: device) != nil { return device }
            }
        }
        return nil
    }

    private func uniquePath(prefix: String = ImportRecord.asidePrefix) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = prefix + formatter.string(from: now())
        var candidate = paths.support.appendingPathComponent(base)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = paths.support.appendingPathComponent("\(base)-\(n)")
            n += 1
        }
        return candidate
    }

    private func move(_ from: URL, to: URL) throws {
        if rename(from.path, to.path) != 0 {
            throw ImportError.fileSystem("cannot move \(from.path) to \(to.path): \(String(cString: strerror(errno)))")
        }
    }

    private func writeJSON(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
