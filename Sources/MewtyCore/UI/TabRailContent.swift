import Foundation

/// What the sidebar lists, from top to bottom.
struct TabRailContent {
    enum EntryID: Hashable {
        case groupHeader(UUID)
        case tab(UUID)
        case subagent(tabID: UUID, subagentID: String)
    }

    enum ReorderItem: Hashable {
        case tab(UUID)
        case group(UUID)

        var entryID: EntryID {
            switch self {
            case let .tab(id): .tab(id)
            case let .group(id): .groupHeader(id)
            }
        }
    }

    enum Entry {
        case groupHeader(TabGroup, members: [TabSnapshot])
        /// - `position`: Counts all tabs from 1, listed or not.
        /// - `subagentCount`: How many of its subagents would be listed if they are shown.
        case tab(TabSnapshot, position: Int, subagentCount: Int, showsSubagents: Bool)
        case subagent(SubagentNode, isLast: Bool, of: TabSnapshot)

        var id: EntryID {
            switch self {
            case let .groupHeader(group, _): .groupHeader(group.id)
            case let .tab(tab, _, _, _): .tab(tab.id)
            case let .subagent(node, _, tab): .subagent(tabID: tab.id, subagentID: node.id)
            }
        }

        fileprivate var tabID: UUID? {
            switch self {
            case .groupHeader: nil
            case let .tab(tab, _, _, _), let .subagent(_, _, tab): tab.id
            }
        }

        fileprivate var groupID: UUID? {
            switch self {
            case let .groupHeader(group, _): group.id
            case let .tab(tab, _, _, _), let .subagent(_, _, tab): tab.group?.id
            }
        }
    }

    let isInbox: Bool
    /// All groups that have tabs, in the order of their first one.
    let groups: [TabGroup]
    private(set) var entries: [Entry] = []

    init(tabs: [TabSnapshot], isInbox: Bool) {
        self.isInbox = isInbox
        var knownGroups = Set<UUID>()
        groups = tabs.compactMap(\.group).filter { knownGroups.insert($0.id).inserted }

        let members = Dictionary(grouping: tabs) { $0.group?.id }
        let positions = Dictionary(uniqueKeysWithValues: zip(tabs.map(\.id), 1...))
        var startedGroups = Set<UUID>()
        for tab in isInbox ? Self.inboxOrder(of: tabs) : tabs {
            if !isInbox, let group = tab.group {
                if startedGroups.insert(group.id).inserted {
                    entries.append(.groupHeader(group, members: members[group.id] ?? []))
                }
                if group.isCollapsed { continue }
            }

            let subagents = tab.listedSubagents(inInbox: isInbox)
            // What put a tab in the Inbox stays visible there even if its tree is collapsed.
            let showsSubagents = !subagents.isEmpty
                && (tab.isSubagentTreeExpanded || (isInbox && subagents.contains(where: \.needsAttention)))
            entries.append(.tab(
                tab,
                position: positions[tab.id] ?? 1,
                subagentCount: subagents.count,
                showsSubagents: showsSubagents
            ))
            if showsSubagents {
                let nodes = subagents.inOrder
                entries += nodes.map { .subagent($0, isLast: $0.id == nodes.last?.id, of: tab) }
            }
        }
    }

    /// Inbox lists ONLY tabs that need intervention or have unread notifications,
    /// ordered strictly by `TabAttentionState.Priority` (main waiting > subagent intervention > unread)
    /// while preserving original tab order within each priority tier.
    /// Running tabs and already-read completed tabs stay in the normal list.
    static func inboxOrder(of tabs: [TabSnapshot]) -> [TabSnapshot] {
        let ranked: [(tab: TabSnapshot, priority: TabAttentionState.Priority, originalIndex: Int)] = tabs
            .enumerated()
            .compactMap { idx, tab in
                guard let attention = tab.attention else { return nil }
                return (tab, attention.priority, idx)
            }
        return ranked
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority {
                    return lhs.priority < rhs.priority
                }
                return lhs.originalIndex < rhs.originalIndex
            }
            .map(\.tab)
    }

    /// The rows of everything an item can trade places with, itself included, from top to bottom:
    /// - For a tab inside a group: the tabs of that group.
    /// - For a group or an ungrouped tab: all top-level whole groups and ungrouped tabs.
    func siblings(of item: ReorderItem) -> [(item: ReorderItem, rows: [EntryID])] {
        guard !isInbox, let dragged = entries.first(where: { $0.id == item.entryID }) else { return [] }
        let scopeGroupID: UUID? = switch item {
        case .group: nil
        case .tab: dragged.groupID
        }
        var siblings: [(item: ReorderItem, rows: [EntryID])] = []
        for entry in entries {
            let unit: ReorderItem? = if let scopeGroupID {
                entry.groupID == scopeGroupID ? entry.tabID.map(ReorderItem.tab) : nil
            } else {
                entry.groupID.map(ReorderItem.group) ?? entry.tabID.map(ReorderItem.tab)
            }
            guard let unit else { continue }
            if siblings.last?.item == unit {
                siblings[siblings.count - 1].rows.append(entry.id)
            } else {
                siblings.append((unit, [entry.id]))
            }
        }
        return siblings
    }

    /// The space between an entry and the next one.
    func spacing(afterEntryAt index: Int) -> CGFloat {
        guard index + 1 < entries.count else { return 2 }
        let (entry, next) = (entries[index], entries[index + 1])
        if case .groupHeader = next { return 14 }
        if !isInbox, entry.groupID != next.groupID { return 14 }

        return switch (entry, next) {
        case (.groupHeader, _), (.subagent, .subagent): 0
        case (.tab, .subagent): 1
        case (.tab, _): 2
        case (.subagent, _): 4
        }
    }
}
