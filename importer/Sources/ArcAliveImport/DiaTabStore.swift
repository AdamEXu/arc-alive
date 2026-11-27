import Foundation

/// Maps one decrypted Dia `tabs.db` (TabStore) into workspaces.
///
/// Layout: `nodes` is the tree (kind, entity_id, parent_id, order, deleted_at,
/// space_id). Containers are `favorites`, `pinned_container` and `window`
/// nodes, each carrying a space id; a window has one node per space. Under
/// them sit `tab` and `group` nodes; a tab's `content_pane` children hold the
/// pages, so a tab with several panes is a split view. Page URLs are in
/// `web_contents`; `supertabs` (chats) and `tab_tasks` (tasks) share the pane
/// slot instead.
public struct DiaTabStoreMapper {
    public let profileID: String
    public let profileName: String

    public init(profileID: String, profileName: String) {
        self.profileID = profileID
        self.profileName = profileName
    }

    public struct Result: Equatable {
        public var workspaces: [Workspace]
        public var skipped: [SkippedItem]
    }

    private struct Node {
        let id: Int64
        let kind: String
        let entityID: String
        let parentID: Int64?
        let order: Int64
        let spaceID: String
    }

    private enum ContainerKind { case favorites, pinned, unpinned }

    public static let allowedSchemes: Set<String> = ["http", "https", "file", "ftp", "chrome", "about", "chrome-extension", "data", "view-source"]

    public func map(_ db: SQLCipherDatabase) throws -> Result {
        let tables = try db.tableNames()
        for required in ["nodes", "spaces"] where !tables.contains(required) {
            throw ImportError.invalidSource("tabs.db has no \(required) table")
        }
        var skipped: [SkippedItem] = []

        let nodeRows = try db.query("SELECT id, kind, entity_id, parent_id, \"order\" AS ord, deleted_at, space_id FROM nodes")
        var allNodes: [Int64: Node] = [:]
        var deleted: Set<Int64> = []
        for row in nodeRows {
            guard let id = row["id"]?.int, let kind = row["kind"]?.string else { continue }
            if let value = row["deleted_at"], !value.isNull { deleted.insert(id) }
            allNodes[id] = Node(id: id, kind: kind, entityID: row["entity_id"]?.string ?? "",
                                parentID: row["parent_id"]?.int, order: row["ord"]?.int ?? 0,
                                spaceID: row["space_id"]?.string ?? "")
        }
        func isLive(_ node: Node) -> Bool {
            var current: Node? = node
            var hops = 0
            while let n = current, hops < 256 {
                if deleted.contains(n.id) { return false }
                current = n.parentID.flatMap { allNodes[$0] }
                hops += 1
            }
            return hops < 256
        }
        let nodes = allNodes.values.filter(isLive)
        var children: [Int64: [Node]] = [:]
        for node in nodes {
            if let parent = node.parentID { children[parent, default: []].append(node) }
        }
        for key in children.keys { children[key]?.sort { ($0.order, $0.id) < ($1.order, $1.id) } }

        let tabs = try rowsByKey(db, tables, "tabs", key: "id")
        let groups = try rowsByKey(db, tables, "tab_groups", key: "id")
        let panes = try rowsByKey(db, tables, "content_panes", key: "id")
        let webContents = try firstRowsByKey(db, tables, "web_contents", key: "content_pane_id", order: "id")
        let supertabs = try rowsByKey(db, tables, "supertabs", key: "content_pane_id")
        let tasks = try rowsByKey(db, tables, "tab_tasks", key: "content_pane_id")
        let liveFolders = try rowsByKey(db, tables, "live_folders", key: "group_id")
        let meetingGroups = try rowsByKey(db, tables, "meeting_tab_groups", key: "group_id")
        let assistantTabs = try rowsByKey(db, tables, "assistant_sessions", key: "tab_id")

        let spaceRows = try db.query("SELECT * FROM spaces")
        var workspaces: [Workspace] = spaceRows.compactMap { row in
            guard let id = row["id"]?.string else { return nil }
            let title = row["title"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? profileName
            return Workspace(sourceID: id, title: title, createdAt: DiaDates.parse(row["creation_date"]))
        }
        workspaces.sort { ($0.createdAt ?? .distantPast, $0.sourceID) < ($1.createdAt ?? .distantPast, $1.sourceID) }

        func workspaceIndex(for spaceID: String) -> Int {
            if let index = workspaces.firstIndex(where: { $0.sourceID == spaceID }) { return index }
            if spaceID.isEmpty, !workspaces.isEmpty { return 0 }
            workspaces.append(Workspace(sourceID: spaceID.isEmpty ? "\(profileID)-default" : spaceID, title: profileName))
            return workspaces.count - 1
        }

        func makeTab(_ node: Node, workspace: String) -> SidebarNode? {
            let tabRow = tabs[node.entityID]
            if assistantTabs[node.entityID] != nil {
                skipped.append(SkippedItem(kind: .aiSession, profile: profileName, workspace: workspace, detail: "assistant session on tab \(node.entityID)"))
            }
            var pages: [TabNode] = []
            for paneNode in children[node.id] ?? [] where paneNode.kind == "content_pane" {
                let pane = panes[paneNode.entityID]
                if supertabs[paneNode.entityID] != nil {
                    let title = supertabs[paneNode.entityID]?["title"]?.string ?? "untitled"
                    skipped.append(SkippedItem(kind: .chat, profile: profileName, workspace: workspace, detail: "chat \"\(title)\""))
                    continue
                }
                if tasks[paneNode.entityID] != nil {
                    skipped.append(SkippedItem(kind: .task, profile: profileName, workspace: workspace, detail: "task \(tasks[paneNode.entityID]?["task_id"]?.string ?? "")"))
                    continue
                }
                guard let web = webContents[paneNode.entityID], let url = web["url"]?.string, !url.isEmpty else {
                    let variant = pane?["variant"]?.string ?? "none"
                    skipped.append(SkippedItem(kind: .unknownContent, profile: profileName, workspace: workspace, detail: "content pane variant \(variant)"))
                    continue
                }
                guard Self.isSupportedURL(url) else {
                    skipped.append(SkippedItem(kind: .unsupportedURL, profile: profileName, workspace: workspace, detail: url))
                    continue
                }
                let customTitle = pane?["custom_title"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                pages.append(TabNode(
                    url: url,
                    title: web["title"]?.string.flatMap { $0.isEmpty ? nil : $0 },
                    customTitle: customTitle,
                    customEmoji: Self.emoji(pane?["custom_icon"]?.string),
                    createdAt: DiaDates.parse(pane?["creation_date"]) ?? DiaDates.parse(tabRow?["creation_date"])))
            }
            switch pages.count {
            case 0:
                if (children[node.id] ?? []).isEmpty {
                    skipped.append(SkippedItem(kind: .emptyTab, profile: profileName, workspace: workspace, detail: "tab \(node.entityID)"))
                }
                return nil
            case 1:
                return .tab(pages[0])
            default:
                let widths = Self.widthFactors(tabRow?["split_view_widths"]?.string, count: pages.count)
                return .split(SplitNode(tabs: pages, orientation: .horizontal, widthFactors: widths))
            }
        }

        func makeChildren(of parent: Node, workspace: String) -> [SidebarNode] {
            (children[parent.id] ?? []).compactMap { child in
                switch child.kind {
                case "tab": return makeTab(child, workspace: workspace)
                case "group": return makeGroup(child, workspace: workspace)
                case "content_pane": return nil
                default:
                    skipped.append(SkippedItem(kind: .unknownContent, profile: profileName, workspace: workspace, detail: "node kind \(child.kind)"))
                    return nil
                }
            }
        }

        func makeGroup(_ node: Node, workspace: String) -> SidebarNode {
            let row = groups[node.entityID]
            let title = row?["title"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled"
            if liveFolders[node.entityID] != nil {
                skipped.append(SkippedItem(kind: .liveFolderReducedToFolder, profile: profileName, workspace: workspace, detail: "live folder \"\(title)\""))
            } else if meetingGroups[node.entityID] != nil {
                skipped.append(SkippedItem(kind: .meetingGroupReducedToFolder, profile: profileName, workspace: workspace, detail: "meeting group \"\(title)\""))
            }
            return .folder(FolderNode(title: title, children: makeChildren(of: node, workspace: workspace), createdAt: DiaDates.parse(row?["creation_date"])))
        }

        let containerKinds: [String: ContainerKind] = ["favorites": .favorites, "pinned_container": .pinned, "window": .unpinned]
        let containers = nodes.filter { containerKinds[$0.kind] != nil }
            .sorted { ($0.kind, $0.order, $0.id) < ($1.kind, $1.order, $1.id) }
        for container in containers {
            let index = workspaceIndex(for: container.spaceID)
            let title = workspaces[index].title
            var items = makeChildren(of: container, workspace: title)
            switch containerKinds[container.kind]! {
            case .pinned:
                workspaces[index].pinned += items
            case .unpinned:
                items = flatten(items, keepSplits: true, workspace: title, skipped: &skipped)
                workspaces[index].unpinned += items
            case .favorites:
                items = flatten(items, keepSplits: false, workspace: title, skipped: &skipped)
                workspaces[index].favorites += items
            }
        }

        let orphanTabs = nodes.filter { ($0.kind == "tab" || $0.kind == "group") && $0.parentID == nil }
        for orphan in orphanTabs {
            skipped.append(SkippedItem(kind: .unknownContent, profile: profileName, detail: "\(orphan.kind) outside any container"))
        }
        return Result(workspaces: workspaces, skipped: skipped)
    }

    /// Arc keeps folders only among pinned tabs, and favorites are single tabs.
    private func flatten(_ items: [SidebarNode], keepSplits: Bool, workspace: String, skipped: inout [SkippedItem]) -> [SidebarNode] {
        var result: [SidebarNode] = []
        for item in items {
            switch item {
            case .tab:
                result.append(item)
            case .split(let split):
                if keepSplits {
                    result.append(item)
                } else {
                    skipped.append(SkippedItem(kind: .splitFlattened, profile: profileName, workspace: workspace, detail: "split view with \(split.tabs.count) tabs"))
                    result += split.tabs.map(SidebarNode.tab)
                }
            case .folder(let folder):
                skipped.append(SkippedItem(kind: .folderFlattened, profile: profileName, workspace: workspace, detail: "folder \"\(folder.title)\""))
                result += flatten(folder.children, keepSplits: keepSplits, workspace: workspace, skipped: &skipped)
            }
        }
        return result
    }

    private func rowsByKey(_ db: SQLCipherDatabase, _ tables: Set<String>, _ table: String, key: String) throws -> [String: SQLRow] {
        guard tables.contains(table) else { return [:] }
        var result: [String: SQLRow] = [:]
        for row in try db.query("SELECT * FROM \"\(table)\"") {
            if let value = row[key]?.string { result[value] = row }
        }
        return result
    }

    private func firstRowsByKey(_ db: SQLCipherDatabase, _ tables: Set<String>, _ table: String, key: String, order: String) throws -> [String: SQLRow] {
        guard tables.contains(table) else { return [:] }
        var result: [String: SQLRow] = [:]
        for row in try db.query("SELECT * FROM \"\(table)\" ORDER BY \"\(order)\"") {
            if let value = row[key]?.string, result[value] == nil { result[value] = row }
        }
        return result
    }

    public static func isSupportedURL(_ url: String) -> Bool {
        guard let colon = url.firstIndex(of: ":") else { return false }
        return allowedSchemes.contains(url[..<colon].lowercased())
    }

    static func emoji(_ icon: String?) -> String? {
        guard let icon, icon.count == 1, let first = icon.unicodeScalars.first,
              first.properties.isEmojiPresentation || (first.properties.isEmoji && icon.unicodeScalars.count > 1) else { return nil }
        return icon
    }

    static func widthFactors(_ text: String?, count: Int) -> [Double] {
        guard let data = text?.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        let values = array.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard values.count == count, values.allSatisfy({ $0 > 0 }) else { return [] }
        let total = values.reduce(0, +)
        return values.map { $0 / total }
    }
}

enum DiaDates {
    private static let formatters: [DateFormatter] = ["yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd'T'HH:mm:ssZ"].map {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = $0
        return formatter
    }

    static func parse(_ value: SQLValue?) -> Date? {
        switch value {
        case .text(let text):
            for formatter in formatters {
                if let date = formatter.date(from: text) { return date }
            }
            return Double(text).flatMap(fromNumber)
        case .integer, .real:
            return value?.double.flatMap(fromNumber)
        default:
            return nil
        }
    }

    private static func fromNumber(_ number: Double) -> Date? {
        if number > 100_000_000_000 { return Date(timeIntervalSince1970: number / 1000) }
        if number > 0 { return Date(timeIntervalSince1970: number) }
        return nil
    }
}
