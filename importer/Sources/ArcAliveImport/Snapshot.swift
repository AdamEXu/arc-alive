import Foundation

/// Browser-neutral result of reading a source browser. Readers produce it,
/// the Arc writer consumes it; neither side sees the other's formats.
public struct MigrationSnapshot: Codable, Equatable {
    public var source: SourceInfo
    public var profiles: [BrowsingProfile]
    public var skipped: [SkippedItem]

    public init(source: SourceInfo, profiles: [BrowsingProfile], skipped: [SkippedItem]) {
        self.source = source
        self.profiles = profiles
        self.skipped = skipped
    }

    public var workspaceCount: Int { profiles.reduce(0) { $0 + $1.workspaces.count } }
    public var tabCount: Int {
        profiles.reduce(0) { total, profile in
            total + profile.workspaces.reduce(0) { $0 + $1.favorites.tabCount + $1.pinned.tabCount + $1.unpinned.tabCount }
        }
    }
}

public struct SourceInfo: Codable, Equatable {
    public var browserID: String
    public var displayName: String
    public var version: String?
    public var appPath: String?
    public var profileRoot: String

    public init(browserID: String, displayName: String, version: String?, appPath: String?, profileRoot: String) {
        self.browserID = browserID
        self.displayName = displayName
        self.version = version
        self.appPath = appPath
        self.profileRoot = profileRoot
    }
}

public struct BrowsingProfile: Codable, Equatable {
    /// Opaque source identifier, for Chromium browsers the directory basename.
    public var id: String
    public var displayName: String
    public var workspaces: [Workspace]
    public var chromium: ChromiumProfileData?

    public init(id: String, displayName: String, workspaces: [Workspace], chromium: ChromiumProfileData?) {
        self.id = id
        self.displayName = displayName
        self.workspaces = workspaces
        self.chromium = chromium
    }
}

public struct ChromiumProfileData: Codable, Equatable {
    public var directory: String
    /// Entries of `directory` (relative paths) that belong to the browsing data.
    public var entries: [String]
    public var encryption: EncryptionRequirement

    public init(directory: String, entries: [String], encryption: EncryptionRequirement) {
        self.directory = directory
        self.entries = entries
        self.encryption = encryption
    }
}

/// Cookies, passwords, cards and protected preference hashes are encrypted
/// with a key derived from this keychain secret.
public struct EncryptionRequirement: Codable, Equatable {
    public var keychainService: String
    public var keychainAccount: String

    public init(keychainService: String, keychainAccount: String) {
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
    }
}

public struct Workspace: Codable, Equatable {
    public var sourceID: String
    public var title: String
    public var createdAt: Date?
    public var favorites: [SidebarNode]
    public var pinned: [SidebarNode]
    public var unpinned: [SidebarNode]

    public init(sourceID: String, title: String, createdAt: Date? = nil, favorites: [SidebarNode] = [], pinned: [SidebarNode] = [], unpinned: [SidebarNode] = []) {
        self.sourceID = sourceID
        self.title = title
        self.createdAt = createdAt
        self.favorites = favorites
        self.pinned = pinned
        self.unpinned = unpinned
    }
}

public indirect enum SidebarNode: Codable, Equatable {
    case tab(TabNode)
    case folder(FolderNode)
    case split(SplitNode)

    public var tabCount: Int {
        switch self {
        case .tab: return 1
        case .folder(let folder): return folder.children.tabCount
        case .split(let split): return split.tabs.count
        }
    }
}

public extension Array where Element == SidebarNode {
    var tabCount: Int { reduce(0) { $0 + $1.tabCount } }
}

public struct TabNode: Codable, Equatable {
    public var url: String
    public var title: String?
    public var customTitle: String?
    public var customEmoji: String?
    public var createdAt: Date?

    public init(url: String, title: String?, customTitle: String? = nil, customEmoji: String? = nil, createdAt: Date? = nil) {
        self.url = url
        self.title = title
        self.customTitle = customTitle
        self.customEmoji = customEmoji
        self.createdAt = createdAt
    }
}

public struct FolderNode: Codable, Equatable {
    public var title: String
    public var children: [SidebarNode]
    public var createdAt: Date?

    public init(title: String, children: [SidebarNode], createdAt: Date? = nil) {
        self.title = title
        self.children = children
        self.createdAt = createdAt
    }
}

public struct SplitNode: Codable, Equatable {
    public enum Orientation: String, Codable { case horizontal, vertical }
    public var tabs: [TabNode]
    public var orientation: Orientation
    /// One factor per tab when known.
    public var widthFactors: [Double]

    public init(tabs: [TabNode], orientation: Orientation = .horizontal, widthFactors: [Double] = []) {
        self.tabs = tabs
        self.orientation = orientation
        self.widthFactors = widthFactors
    }
}

public struct SkippedItem: Codable, Equatable {
    public enum Kind: String, Codable, CaseIterable {
        case chat
        case task
        case aiSession
        case liveFolderReducedToFolder
        case meetingGroupReducedToFolder
        case linkRules
        case unsupportedURL
        case emptyTab
        case folderFlattened
        case splitFlattened
        case profileData
        case temporaryProfile
        case unknownContent

        public var summary: String {
            switch self {
            case .chat: return "chats"
            case .task: return "tasks"
            case .aiSession: return "AI sessions"
            case .liveFolderReducedToFolder: return "live folders (kept as plain folders)"
            case .meetingGroupReducedToFolder: return "meeting groups (kept as plain folders)"
            case .linkRules: return "link rules"
            case .unsupportedURL: return "tabs with addresses Arc cannot open"
            case .emptyTab: return "tabs without an address"
            case .folderFlattened: return "folders among open tabs or favorites (tabs kept, folder removed)"
            case .splitFlattened: return "split views among favorites (tabs kept separately)"
            case .profileData: return "logins, cookies and history of additional profiles"
            case .temporaryProfile: return "temporary sign-in profiles"
            case .unknownContent: return "unrecognized items"
            }
        }
    }

    public var kind: Kind
    public var profile: String?
    public var workspace: String?
    public var detail: String

    public init(kind: Kind, profile: String? = nil, workspace: String? = nil, detail: String) {
        self.kind = kind
        self.profile = profile
        self.workspace = workspace
        self.detail = detail
    }
}

public extension Array where Element == SkippedItem {
    /// One line per kind, for the log.
    func summaryLines() -> [String] {
        let grouped = Dictionary(grouping: self, by: \.kind)
        return SkippedItem.Kind.allCases.compactMap { kind in
            guard let items = grouped[kind] else { return nil }
            return "skipped \(items.count) \(kind.summary)"
        }
    }
}
