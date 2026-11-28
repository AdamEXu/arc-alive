import Darwin
import Foundation

/// Which parts of an Arc profile a rollback backup leaves out: data Chromium rebuilds by itself
/// and that an older engine must not read in a newer engine's format. Everything else, including
/// every database, storage directory and Arc's own files, is backed up.
public enum ProfileBackupScope {
    static let userDataEntries: [String] = [
        "GrShaderCache",
        "ShaderCache",
        "GraphiteDawnCache",
        "GPUPersistentCache",
        "component_crx_cache",
        "extensions_crx_cache",
        "Crashpad",
        "BrowserMetrics",
        "BrowserMetrics-spare.pma",
        "Webstore Downloads",
        "OptGuidePredictionModels",
        "optimization_guide_model_store",
    ]

    // Service Worker/ScriptCache stays: registrations whose scripts are missing make Chromium
    // discard all service worker storage, push subscriptions included.
    static let profileEntries: [String] = [
        "Cache",
        "Code Cache",
        "GPUCache",
        "DawnCache",
        "DawnGraphiteCache",
        "DawnWebGPUCache",
        "Service Worker/CacheStorage",
        "Shared Dictionary",
        "blob_storage",
        "optimization_guide_hint_cache_store",
        "optimization_guide_model_metadata_store",
    ]

    static let bucketDirectory = "WebStorage"
    static let bucketEntries: [String] = ["CacheStorage"]

    public static func isProfileDirectoryName(_ name: String) -> Bool {
        name == "Default" || name.hasPrefix("Profile ") || name == "Guest Profile" || name == "System Profile"
    }

    /// Relative paths under `root` that exist and fall outside the backup, for both the Arc layout
    /// (`User Data/<profile>`) and a bare Chromium user data directory.
    public static func skippedPaths(under root: URL) -> Set<String> {
        var paths = Set<String>()
        for layoutRoot in ["User Data", ""] {
            let prefix = layoutRoot.isEmpty ? "" : "\(layoutRoot)/"
            let layoutURL = layoutRoot.isEmpty ? root : root.appendingPathComponent(layoutRoot, isDirectory: true)
            guard isRealDirectory(layoutURL) else { continue }
            for entry in userDataEntries where exists(layoutURL.appendingPathComponent(entry)) {
                paths.insert(prefix + entry)
            }
            for name in names(in: layoutURL) where isProfileDirectoryName(name) {
                let profile = layoutURL.appendingPathComponent(name, isDirectory: true)
                guard isRealDirectory(profile) else { continue }
                for entry in profileEntries where exists(profile.appendingPathComponent(entry)) {
                    paths.insert("\(prefix)\(name)/\(entry)")
                }
                let buckets = profile.appendingPathComponent(bucketDirectory, isDirectory: true)
                guard isRealDirectory(buckets) else { continue }
                for bucket in names(in: buckets) {
                    for entry in bucketEntries where exists(buckets.appendingPathComponent(bucket).appendingPathComponent(entry)) {
                        paths.insert("\(prefix)\(name)/\(bucketDirectory)/\(bucket)/\(entry)")
                    }
                }
            }
        }
        return paths
    }

    static func names(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    static func exists(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
    }
}

/// Copies a directory tree, leaving out `skipping` (relative paths). Subtrees that contain nothing
/// to skip are cloned with one `clonefile` call each, which on APFS costs a fraction of a per-file
/// copy; other volumes fall back to `copyfile`.
public struct ProfileTreeCopier {
    public struct Result: Equatable, Sendable {
        public var clonedEntries = 0
        public var copiedEntries = 0
        public var skippedEntries = 0
    }

    let skipping: Set<String>
    let ancestors: Set<String>

    public init(skipping: Set<String>) {
        self.skipping = skipping
        var ancestors = Set<String>()
        for path in skipping {
            var components = path.split(separator: "/").map(String.init)
            components.removeLast()
            while !components.isEmpty {
                ancestors.insert(components.joined(separator: "/"))
                components.removeLast()
            }
        }
        self.ancestors = ancestors
    }

    @discardableResult
    public func copy(from source: URL, to destination: URL) throws -> Result {
        var result = Result()
        do {
            try copyDirectory(source: source, destination: destination, relative: "", result: &result)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return result
    }

    /// Bytes of regular files the copy would write, for volumes that cannot clone.
    public func size(of source: URL) throws -> UInt64 {
        try size(directory: source, relative: "")
    }

    private func childRelative(_ relative: String, _ name: String) -> String {
        relative.isEmpty ? name : "\(relative)/\(name)"
    }

    private func copyDirectory(source: URL, destination: URL, relative: String, result: inout Result) throws {
        guard mkdir(destination.path, 0o700) == 0 else { throw Self.posixError() }
        for name in try FileManager.default.contentsOfDirectory(atPath: source.path).sorted() {
            let child = childRelative(relative, name)
            if skipping.contains(child) {
                result.skippedEntries += 1
                continue
            }
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            if ancestors.contains(child), ProfileBackupScope.isRealDirectory(from) {
                try copyDirectory(source: from, destination: to, relative: child, result: &result)
            } else {
                try copyEntry(from: from, to: to, result: &result)
            }
        }
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else {
            throw Self.posixError()
        }
    }

    private func copyEntry(from source: URL, to destination: URL, result: inout Result) throws {
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            result.clonedEntries += 1
            return
        }
        try FileUtilities.removeItemIfExists(at: destination)
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        guard copyfile(source.path, destination.path, nil, flags) == 0 else { throw Self.posixError() }
        result.copiedEntries += 1
    }

    private func size(directory: URL, relative: String) throws -> UInt64 {
        var total: UInt64 = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let child = childRelative(relative, name)
            if skipping.contains(child) { continue }
            let url = directory.appendingPathComponent(name)
            if ancestors.contains(child), ProfileBackupScope.isRealDirectory(url) {
                total += try size(directory: url, relative: child)
            } else if ProfileBackupScope.isRealDirectory(url) {
                total += try FileUtilities.directorySize(at: url)
            } else {
                var status = stat()
                if lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG {
                    total += UInt64(status.st_size)
                }
            }
        }
        return total
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
