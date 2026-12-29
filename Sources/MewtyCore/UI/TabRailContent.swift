import Foundation

/// What the sidebar lists, from top to bottom.
struct TabRailContent {
    enum EntryID: Hashable {
        case groupHeader(UUID)
        case tab(UUID)
        case subagent(tabID: UUID, subagentID: String)
    }

    enum Entry {
        case groupHeader(TabGroup, members: [TabSnapshot])
        /// - `position`: Counts all tabs from 1, listed or not.
        /// - `subagentCount`: How many of its subagents would be listed if they are shown.
        case tab(TabSnapshot, position: Int, subagentCount: Int, showsSubagents: Bool)
        case subagent(SubagentTreeItem, of: TabSnapshot)

        var id: EntryID {
            switch self {
            case let .groupHeader(group, _): .groupHeader(group.id)
            case let .tab(tab, _, _, _): .tab(tab.id)
            case let .subagent(item, tab): .subagent(tabID: tab.id, subagentID: item.node.id)
            }
        }

        fileprivate var groupID: UUID? {
            switch self {
            case let .groupHeader(group, _): group.id
            case let .tab(tab, _, _, _), let .subagent(_, tab): tab.group?.id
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
                entries += subagents.flattenedTreeItems().map { .subagent($0, of: tab) }
            }
        }
    }

    /// The tabs that belong in the Inbox, the most pressing first.
    private static func inboxOrder(of tabs: [TabSnapshot]) -> [TabSnapshot] {
        let reasons: [(TabSnapshot) -> Bool] = [
            \.isWaitingForIntervention, \.hasUnreadNotification, \.isCompletedAgent, \.isRunningOrActive,
        ]
        let ranked = tabs.map { tab in (tab: tab, rank: reasons.firstIndex { $0(tab) }) }
        return reasons.indices.flatMap { rank in ranked.filter { $0.rank == rank }.map(\.tab) }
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
