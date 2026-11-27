import Foundation

/// Builds Arc's `StorableSidebar.json` and `StorableWindows.json` from a
/// snapshot, in the shapes Arc 1.174.3 wrote and accepted with freshly
/// generated ids. Swift keyed containers encode as alternating key/value
/// arrays, hence the `[id, object, id, object]` lists.
public struct ArcSidebarBuilder {
    public struct Output {
        public var sidebar: [String: Any]
        public var windows: [String: Any]
        public var spaceIDs: [String]
        public var itemCount: Int
    }

    public var makeID: () -> String
    public var now: Date
    public var deviceID: String

    public init(makeID: @escaping () -> String = { UUID().uuidString }, now: Date = Date(), deviceID: String) {
        self.makeID = makeID
        self.now = now
        self.deviceID = deviceID
    }

    private final class Items {
        var list: [Any] = []
        var count = 0
        func add(_ id: String, _ object: [String: Any]) {
            list.append(id)
            list.append(object)
            count += 1
        }
    }

    public func build(_ snapshot: MigrationSnapshot) -> Output {
        let items = Items()
        var spaces: [Any] = []
        var spaceIDs: [String] = []
        let topAppsID = makeID()
        var favoriteIDs: [String] = []

        for profile in snapshot.profiles {
            for workspace in profile.workspaces {
                let spaceID = makeID()
                let pinnedID = makeID()
                let unpinnedID = makeID()
                spaceIDs.append(spaceID)

                let pinnedChildren = workspace.pinned.map { add($0, parent: pinnedID, items: items) }
                items.add(pinnedID, container(id: pinnedID, type: ["spaceItems": ["_0": spaceID]], children: pinnedChildren))
                let unpinnedChildren = workspace.unpinned.map { add($0, parent: unpinnedID, items: items) }
                items.add(unpinnedID, container(id: unpinnedID, type: ["spaceItems": ["_0": spaceID]], children: unpinnedChildren))
                for favorite in workspace.favorites {
                    favoriteIDs.append(add(favorite, parent: topAppsID, items: items))
                }

                spaces.append(spaceID)
                spaces.append([
                    "id": spaceID,
                    "title": workspace.title,
                    "profile": ["default": true],
                    "containerIDs": ["unpinned", unpinnedID, "pinned", pinnedID],
                    "newContainerIDs": [["unpinned": ["_0": ["shared": [String: Any]()]]], unpinnedID, ["pinned": [String: Any]()], pinnedID],
                    "customInfo": ["iconType": ["icon": "planet"]]
                ] as [String: Any])
            }
        }
        items.add(topAppsID, container(id: topAppsID, type: ["topApps": ["_0": ["default": true]]], children: favoriteIDs))

        let sidebar: [String: Any] = [
            "version": 1,
            "sidebar": [
                "containers": [
                    ["global": [String: Any]()],
                    [
                        "spaces": spaces,
                        "items": items.list,
                        "topAppsContainerIDs": [["default": true], topAppsID]
                    ] as [String: Any]
                ]
            ],
            "sidebarSyncState": [
                "syncMetadata": ["hasCreatedPrivateSubscription": false, "hasCreatedCustomZone": false],
                "container": ["value": ["version": 6, "topAppsContainerIDs": [Any](), "orderedSpaceIDs": [Any]()]],
                "spaceModels": [Any](),
                "items": [Any]()
            ] as [String: Any],
            "firebaseSyncState": [
                "syncHealthStatus": ["off": [String: Any]()],
                "unacknowledgedItemDeletions": [Any](),
                "currentPublishTransactionRetryCount": 0,
                "syncData": [
                    "spaceModels": [Any](),
                    "orderedSpaceIDs": ["lastChangedDevice": "unknown", "value": [Any](), "lastChangeDate": -63114076800],
                    "items": [Any]()
                ] as [String: Any],
                "publishInProgress": false
            ] as [String: Any]
        ]
        return Output(sidebar: sidebar, windows: windows(focusing: spaceIDs.first), spaceIDs: spaceIDs, itemCount: items.count)
    }

    private func container(id: String, type: [String: Any], children: [String]) -> [String: Any] {
        item(id: id, title: nil, parent: nil, children: children, data: ["itemContainer": ["containerType": type]], createdAt: now)
    }

    private func item(id: String, title: String?, parent: String?, children: [String], data: [String: Any], createdAt: Date?) -> [String: Any] {
        [
            "id": id,
            "title": title as Any? ?? NSNull(),
            "parentID": parent as Any? ?? NSNull(),
            "childrenIds": children,
            "data": data,
            "createdAt": (createdAt ?? now).timeIntervalSinceReferenceDate,
            "isUnread": false,
            "originatingDevice": deviceID
        ]
    }

    @discardableResult
    private func add(_ node: SidebarNode, parent: String, items: Items) -> String {
        let id = makeID()
        switch node {
        case .tab(let tab):
            items.add(id, tabItem(id: id, tab: tab, parent: parent))
        case .folder(let folder):
            let children = folder.children.map { add($0, parent: id, items: items) }
            items.add(id, item(id: id, title: folder.title, parent: parent, children: children, data: ["list": [String: Any]()], createdAt: folder.createdAt))
        case .split(let split):
            let children = split.tabs.map { tab -> String in
                let childID = makeID()
                items.add(childID, tabItem(id: childID, tab: tab, parent: id))
                return childID
            }
            let widths = split.widthFactors.count == split.tabs.count ? split.widthFactors : []
            items.add(id, item(id: id, title: nil, parent: parent, children: children, data: [
                "splitView": [
                    "itemWidthFactors": widths,
                    "timeLastActiveAt": NSNull(),
                    "customInfo": NSNull(),
                    "layoutOrientation": split.orientation.rawValue,
                    "focusItemID": NSNull()
                ] as [String: Any]
            ], createdAt: split.tabs.first?.createdAt))
        }
        return id
    }

    private func tabItem(id: String, tab: TabNode, parent: String) -> [String: Any] {
        var data: [String: Any] = [
            "savedURL": tab.url,
            "savedTitle": tab.title ?? tab.customTitle ?? tab.url,
            "savedMuteStatus": "allowAudio"
        ]
        if let emoji = tab.customEmoji, let scalar = emoji.unicodeScalars.first {
            data["customInfo"] = ["iconType": ["emoji_v2": emoji, "emoji": Int(scalar.value)]]
        }
        return item(id: id, title: tab.customTitle, parent: parent, children: [], data: ["tab": data], createdAt: tab.createdAt)
    }

    func windows(focusing spaceID: String?) -> [String: Any] {
        let windowID = makeID()
        let contentID = makeID()
        var window: [String: Any] = [
            "id": windowID,
            "contents": [
                "windowContents": [contentID, ["id": contentID]],
                "splitViewState": ["windowContentIDs": [contentID], "focusedContentID": contentID],
                "windowContentSidebarItemMap": ["keysToValues": [Any]()]
            ] as [String: Any],
            "expandedItems": [Any](),
            "itemCreatedDates": [Any](),
            "spacesWithCollapsedPinnedSections": [Any](),
            "itemLastActiveDates": [Any](),
            "style": ["standard": ["sidebarContext": ["global": [String: Any]()]]],
            "stayOnTop": false,
            "sidebarWidth": 228,
            "sidebarMode": "anchored"
        ]
        var result: [String: Any] = [
            "version": 1,
            "sidebarViewPreferences": ["sidebarWidth": 228, "sidebarMode": "anchored"]
        ]
        if let spaceID {
            window["focusedSpaceID"] = spaceID
            result["lastFocusedSpaceID"] = spaceID
        }
        result["windows"] = [window]
        return result
    }
}

/// Referential checks on the generated files before Arc ever reads them.
public enum ArcSidebarValidator {
    public static func validate(sidebar: [String: Any], windows: [String: Any]) throws {
        guard let containers = (sidebar["sidebar"] as? [String: Any])?["containers"] as? [Any], containers.count == 2,
              let main = containers[1] as? [String: Any],
              let itemList = main["items"] as? [Any], let spaceList = main["spaces"] as? [Any],
              let topApps = main["topAppsContainerIDs"] as? [Any] else {
            throw ImportError.validation("sidebar has no containers")
        }
        let items = try pairs(itemList, "items")
        let spaces = try pairs(spaceList, "spaces")
        for (id, item) in items {
            guard item["id"] as? String == id else { throw ImportError.validation("item \(id) has a different id") }
            guard let children = item["childrenIds"] as? [String] else { throw ImportError.validation("item \(id) has no childrenIds") }
            for child in children {
                guard let childItem = items[child] else { throw ImportError.validation("item \(id) lists missing child \(child)") }
                guard childItem["parentID"] as? String == id else { throw ImportError.validation("child \(child) does not point back to \(id)") }
            }
            if let parent = item["parentID"] as? String {
                guard let parentItem = items[parent], (parentItem["childrenIds"] as? [String])?.contains(id) == true else {
                    throw ImportError.validation("item \(id) has parent \(parent) that does not list it")
                }
            }
            guard let data = item["data"] as? [String: Any], data.count == 1 else { throw ImportError.validation("item \(id) has no data") }
            if let tab = data["tab"] as? [String: Any] {
                guard let url = tab["savedURL"] as? String, !url.isEmpty else { throw ImportError.validation("tab \(id) has no URL") }
            }
            guard item["createdAt"] is Double, item["originatingDevice"] is String, item["isUnread"] is Bool else {
                throw ImportError.validation("item \(id) is missing common fields")
            }
        }
        var claimed = Set<String>()
        for (spaceID, space) in spaces {
            guard space["id"] as? String == spaceID, space["profile"] is [String: Any] else { throw ImportError.validation("space \(spaceID) is malformed") }
            guard let legacy = space["containerIDs"] as? [Any], let modern = space["newContainerIDs"] as? [Any],
                  legacy.count == 4, modern.count == 4 else { throw ImportError.validation("space \(spaceID) has no containers") }
            let legacyIDs = [legacy[1], legacy[3]].compactMap { $0 as? String }
            let modernIDs = [modern[1], modern[3]].compactMap { $0 as? String }
            guard Set(legacyIDs) == Set(modernIDs), legacyIDs.count == 2 else { throw ImportError.validation("space \(spaceID) container lists differ") }
            for containerID in legacyIDs {
                guard let container = items[containerID],
                      let type = ((container["data"] as? [String: Any])?["itemContainer"] as? [String: Any])?["containerType"] as? [String: Any],
                      ((type["spaceItems"] as? [String: Any])?["_0"] as? String) == spaceID,
                      container["parentID"] is NSNull else {
                    throw ImportError.validation("space \(spaceID) container \(containerID) is not its item container")
                }
                guard claimed.insert(containerID).inserted else { throw ImportError.validation("container \(containerID) is shared") }
            }
        }
        guard topApps.count == 2, let topAppsID = topApps[1] as? String, let top = items[topAppsID],
              ((top["data"] as? [String: Any])?["itemContainer"] as? [String: Any]) != nil else {
            throw ImportError.validation("top apps container missing")
        }
        claimed.insert(topAppsID)
        for (id, item) in items where item["parentID"] is NSNull && !claimed.contains(id) {
            throw ImportError.validation("item \(id) is not reachable")
        }
        guard let windowList = windows["windows"] as? [[String: Any]], !windowList.isEmpty else { throw ImportError.validation("no window") }
        for window in windowList {
            if let focused = window["focusedSpaceID"] as? String, spaces[focused] == nil {
                throw ImportError.validation("window focuses unknown space \(focused)")
            }
        }
        if let focused = windows["lastFocusedSpaceID"] as? String, spaces[focused] == nil {
            throw ImportError.validation("unknown last focused space \(focused)")
        }
        for object in [sidebar, windows] {
            _ = try JSONSerialization.data(withJSONObject: object)
        }
    }

    private static func pairs(_ list: [Any], _ name: String) throws -> [String: [String: Any]] {
        guard list.count % 2 == 0 else { throw ImportError.validation("\(name) list has odd length") }
        var result: [String: [String: Any]] = [:]
        var index = 0
        while index < list.count {
            guard let id = list[index] as? String, let object = list[index + 1] as? [String: Any] else {
                throw ImportError.validation("\(name) entry \(index / 2) is malformed")
            }
            guard result.updateValue(object, forKey: id) == nil else { throw ImportError.validation("duplicate id \(id) in \(name)") }
            index += 2
        }
        return result
    }
}
