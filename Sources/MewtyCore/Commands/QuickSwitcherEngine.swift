import Foundation

// MARK: - Command Palette & Quick Switcher Domain Models

public enum PaletteCommand: String, CaseIterable, Equatable, Sendable {
    case nextWaitingTab
    case toggleSubagentTree
    case toggleSidebar
    case toggleInbox
    case toggleDetailsPanel
    case clearScreen
    case reloadConfig
    case openSettings
    case openThemes
    case increaseFontSize
    case decreaseFontSize
    case resetFontSize
    case toggleFullScreen
    case newGroup
    case removeFromGroup
    case closeActiveTab

    /// Whether it leads to another window, which keeps the keyboard.
    var opensSettings: Bool {
        self == .openSettings || self == .openThemes
    }

    public var title: String {
        switch self {
        case .nextWaitingTab: "Jump to Next Waiting Tab"
        case .toggleSubagentTree: "Toggle Subagent Tree"
        case .toggleSidebar: "Toggle Left Sidebar"
        case .toggleInbox: "Toggle Inbox Filter"
        case .toggleDetailsPanel: "Toggle Details Panel"
        case .clearScreen: "Clear Screen"
        case .reloadConfig: "Reload Configuration"
        case .openSettings: "Open Settings"
        case .openThemes: "Appearance & Themes"
        case .increaseFontSize: "Increase Font Size"
        case .decreaseFontSize: "Decrease Font Size"
        case .resetFontSize: "Reset Font Size"
        case .toggleFullScreen: "Toggle Full Screen"
        case .newGroup: "New Group"
        case .removeFromGroup: "Remove from Group"
        case .closeActiveTab: "Close Active Tab"
        }
    }

    public var subtitle: String {
        switch self {
        case .nextWaitingTab: "Focus next tab that needs your attention"
        case .toggleSubagentTree: "Expand or collapse subagents under the active tab"
        case .toggleSidebar: "Hide or show the conversation rail"
        case .toggleInbox: "Filter sidebar to waiting, completed & running agents"
        case .toggleDetailsPanel: "Show or hide right-side Info & Prompts inspector"
        case .clearScreen: "Ghostty clear_screen on active terminal"
        case .reloadConfig: "Hot-reload Ghostty config, Mewty settings & themes"
        case .openSettings: "Configure shell, agents, view & appearance"
        case .openThemes: "Browse and switch Mewty color themes"
        case .increaseFontSize: "Zoom active terminal font larger"
        case .decreaseFontSize: "Zoom active terminal font smaller"
        case .resetFontSize: "Restore configured terminal font size"
        case .toggleFullScreen: "Enter or exit macOS native full screen"
        case .newGroup: "Put the active tab into a group of its own"
        case .removeFromGroup: "Take the active tab out of its group"
        case .closeActiveTab: "Terminate and close the active tab"
        }
    }

    public var shortcut: Shortcut? {
        switch self {
        case .nextWaitingTab: .nextWaitingTab
        case .toggleSubagentTree: .toggleSubagentTree
        case .toggleSidebar: .toggleSidebar
        case .toggleInbox: .toggleInbox
        case .toggleDetailsPanel: .toggleDetailsPanel
        case .clearScreen: .clearScreen
        case .reloadConfig: .reloadConfiguration
        case .openSettings: .openSettings
        case .openThemes, .newGroup, .removeFromGroup: nil
        case .increaseFontSize: .increaseFontSize
        case .decreaseFontSize: .decreaseFontSize
        case .resetFontSize: .resetFontSize
        case .toggleFullScreen: .toggleFullScreen
        case .closeActiveTab: .closeTab
        }
    }

    public var symbolName: String {
        switch self {
        case .nextWaitingTab: "bell.badge"
        case .toggleSubagentTree: "list.bullet.indent"
        case .toggleSidebar: "sidebar.left"
        case .toggleInbox: "tray"
        case .toggleDetailsPanel: "sidebar.right"
        case .clearScreen: "sparkles"
        case .reloadConfig: "arrow.clockwise"
        case .openSettings: "gearshape"
        case .openThemes: "paintpalette"
        case .increaseFontSize: "plus.magnifyingglass"
        case .decreaseFontSize: "minus.magnifyingglass"
        case .resetFontSize: "textformat.size"
        case .toggleFullScreen: "arrow.up.left.and.arrow.down.right"
        case .newGroup: "folder.badge.plus"
        case .removeFromGroup: "folder.badge.minus"
        case .closeActiveTab: "xmark.circle"
        }
    }

    public var keywords: String {
        switch self {
        case .nextWaitingTab: "waiting attention input permission notification next"
        case .toggleSubagentTree: "subagent tree expand collapse fold children"
        case .toggleSidebar: "sidebar rail hide show fullscreen zen"
        case .toggleInbox: "inbox notifications unread filter"
        case .toggleDetailsPanel: "details inspector info prompts right panel"
        case .clearScreen: "clear screen scrollback reset ghostty"
        case .reloadConfig: "reload config ghostty settings theme refresh"
        case .openSettings: "settings preferences config"
        case .openThemes: "themes colors appearance palette mewty"
        case .increaseFontSize: "font zoom bigger larger increase"
        case .decreaseFontSize: "font zoom smaller decrease"
        case .resetFontSize: "font zoom reset default size"
        case .toggleFullScreen: "fullscreen window maximize"
        case .newGroup: "group tabs organize create"
        case .removeFromGroup: "group ungroup tabs organize leave"
        case .closeActiveTab: "close tab kill exit"
        }
    }
}

public enum QuickSwitcherAction: Equatable, Sendable {
    case selectTab(UUID)
    case selectSubagent(tabID: UUID, subagentID: String)
    case launchTab(TabLaunchProfile)
    case runCommand(PaletteCommand)
    case moveActiveTabToGroup(UUID)
}

public struct QuickSwitcherItem: Identifiable, Equatable, Sendable {
    public enum Category: Int, Equatable, Sendable {
        case tab = 0
        case subagent = 1
        case launch = 2
        case command = 3
    }

    /// The status dot shown beside a tab or subagent; launchers and commands have none.
    public enum Indicator: Equatable, Sendable {
        case tab(AgentStatus)
        case subagent(SubagentState)
    }

    public let id: String
    public let title: String
    public let subtitle: String?
    public let category: Category
    public let agentKind: AgentKind?
    public let indicator: Indicator?
    /// Whether this row itself asks for the user. A tab whose subagent needs attention is
    /// represented by that subagent's own row.
    public let needsAttention: Bool
    public let symbolName: String?
    public let shortcutHint: String?
    public let keywords: String
    public let action: QuickSwitcherAction

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        category: Category,
        agentKind: AgentKind? = nil,
        indicator: Indicator? = nil,
        needsAttention: Bool = false,
        symbolName: String? = nil,
        shortcutHint: String? = nil,
        keywords: String = "",
        action: QuickSwitcherAction
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.agentKind = agentKind
        self.indicator = indicator
        self.needsAttention = needsAttention
        self.symbolName = symbolName
        self.shortcutHint = shortcutHint
        self.keywords = keywords
        self.action = action
    }

    public var isFinishedSubagent: Bool {
        if case let .subagent(state) = indicator { state.isFinished } else { false }
    }
}

// MARK: - Pure Fuzzy Search & Ranking Engine

/// Stateless, pure-domain fuzzy search engine powering `QuickSwitcherPanel` (`⌘⇧P`).
public enum QuickSwitcherSearchEngine {
    public static func buildCatalog(
        snapshots: [TabSnapshot],
        defaultAgent: AgentKind = .claude
    ) -> [QuickSwitcherItem] {
        var items: [QuickSwitcherItem] = []

        for (index, snapshot) in snapshots.enumerated() {
            let slotHint: String?
            if index < 8 {
                slotHint = KeyCombination.goToTab(index + 1).description
            } else if index == snapshots.count - 1 {
                slotHint = KeyCombination.goToTab(9).description
            } else {
                slotHint = nil
            }

            let statusTag: String = switch snapshot.status {
            case .waitingInput: "waiting attention input"
            case .running: "running working active"
            case .idle: "idle ready"
            }
            var subParts: [String] = []
            if snapshot.agentKind != .shell {
                subParts.append(snapshot.agentKind.displayName)
            }
            if let branch = snapshot.gitBranch, !branch.isEmpty {
                subParts.append(branch)
            }
            subParts.append(PathUtils.abbreviateHome(snapshot.workingDirectory))

            items.append(QuickSwitcherItem(
                id: "tab:\(snapshot.id.uuidString)",
                title: snapshot.displayTitle,
                subtitle: subParts.joined(separator: " · "),
                category: .tab,
                agentKind: snapshot.agentKind,
                indicator: .tab(snapshot.status),
                needsAttention: TabAttention.isNeededByTabItself(
                    status: snapshot.status,
                    hasUnreadNotification: snapshot.hasUnreadNotification
                ),
                shortcutHint: slotHint,
                keywords: "\(snapshot.projectName) \(snapshot.agentTitle ?? "") \(snapshot.agentKind.displayName) \(snapshot.agentKind.displayTitle) \(snapshot.workingDirectory) \(snapshot.gitBranch ?? "") \(statusTag) \(snapshot.latestNotification ?? "")",
                action: .selectTab(snapshot.id)
            ))

            for treeItem in snapshot.subagents.flattenedTreeItems() {
                let sub = treeItem.node
                let subStatusTag = switch sub.state {
                case .running: "running working active"
                case .waitingInput: "waiting attention input"
                case .done: "done idle finished"
                case .failed: "error failed attention"
                }
                let subDetail = [snapshot.displayTitle, sub.displayDetail]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")

                items.append(QuickSwitcherItem(
                    id: "sub:\(snapshot.id.uuidString):\(sub.id)",
                    title: sub.name,
                    subtitle: subDetail,
                    category: .subagent,
                    agentKind: snapshot.agentKind,
                    indicator: .subagent(sub.state),
                    needsAttention: sub.needsAttention,
                    shortcutHint: nil,
                    keywords: "subagent \(sub.name) \(sub.task ?? "") \(sub.activity ?? "") \(snapshot.displayTitle) \(snapshot.projectName) \(snapshot.agentKind.displayName) \(snapshot.agentKind.displayTitle) \(subStatusTag)",
                    action: .selectSubagent(tabID: snapshot.id, subagentID: sub.id)
                ))
            }
        }

        let resolvedDefault: AgentKind = AgentKind.codingAgents.contains(defaultAgent) ? defaultAgent : .claude
        let orderedAgents = AgentKind.orderedCodingAgents(defaultFirst: resolvedDefault)
        for agent in orderedAgents {
            let isDefault = (agent == resolvedDefault)
            let title = agent.displayTitle
            items.append(QuickSwitcherItem(
                id: "launch:\(agent.rawValue)",
                title: "New \(title) Tab",
                subtitle: "Launch \(agent.displayName) coding agent in active directory",
                category: .launch,
                symbolName: "sparkles",
                shortcutHint: isDefault ? Shortcut.newDefaultAgentTab.description : nil,
                keywords: "new launch start open agent \(agent.displayName) \(title)",
                action: .launchTab(.agent(agent))
            ))
        }
        items.append(QuickSwitcherItem(
            id: "launch:shell",
            title: "New Shell Tab",
            subtitle: "Open a new terminal tab",
            category: .launch,
            symbolName: "terminal",
            shortcutHint: Shortcut.newTab.description,
            keywords: "new launch shell terminal zsh bash tab",
            action: .launchTab(.shell())
        ))

        let activeGroup = snapshots.first(where: \.isActive)?.group
        var listedGroups = Set([activeGroup?.id])
        for group in snapshots.compactMap(\.group) where listedGroups.insert(group.id).inserted {
            items.append(QuickSwitcherItem(
                id: "group:\(group.id.uuidString)",
                title: "Move to Group “\(group.name)”",
                subtitle: "Put the active tab into this group",
                category: .command,
                symbolName: "folder",
                keywords: "command group tabs organize join",
                action: .moveActiveTabToGroup(group.id)
            ))
        }

        for cmd in PaletteCommand.allCases where cmd != .removeFromGroup || activeGroup != nil {
            items.append(QuickSwitcherItem(
                id: "cmd:\(cmd.rawValue)",
                title: cmd.title,
                subtitle: cmd.subtitle,
                category: .command,
                symbolName: cmd.symbolName,
                shortcutHint: cmd.shortcut?.description,
                keywords: "command \(cmd.keywords)",
                action: .runCommand(cmd)
            ))
        }

        return items
    }

    public static func filter(
        items: [QuickSwitcherItem],
        query rawQuery: String
    ) -> [QuickSwitcherItem] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        var attentionOnly = false
        var commandsOnly = false
        var effectiveQuery = trimmed

        if effectiveQuery.hasPrefix("!") {
            attentionOnly = true
            effectiveQuery = String(effectiveQuery.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if effectiveQuery.hasPrefix(">") {
            commandsOnly = true
            effectiveQuery = String(effectiveQuery.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else {
            let lower = effectiveQuery.lowercased()
            let prefix = "status:waiting"
            if lower == prefix || lower.hasPrefix(prefix + " ") {
                attentionOnly = true
                effectiveQuery = String(effectiveQuery.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }

        let pool = items.filter { item in
            if attentionOnly {
                guard item.category == .tab || item.category == .subagent else { return false }
                return item.needsAttention
            }
            if commandsOnly {
                return item.category == .command || item.category == .launch
            }
            return true
        }

        if effectiveQuery.isEmpty {
            return defaultOrder(pool)
        }

        let tokens = effectiveQuery
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return defaultOrder(pool) }

        var scored: [(item: QuickSwitcherItem, score: Int, originalIndex: Int)] = []
        scored.reserveCapacity(pool.count)

        for (idx, item) in pool.enumerated() {
            guard let score = scoreItem(item, tokens: tokens) else { continue }
            scored.append((item, score, idx))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.item.category.rawValue != rhs.item.category.rawValue {
                    return lhs.item.category.rawValue < rhs.item.category.rawValue
                }
                return lhs.originalIndex < rhs.originalIndex
            }
            .map(\.item)
    }

    private static func defaultOrder(_ items: [QuickSwitcherItem]) -> [QuickSwitcherItem] {
        var waiting: [QuickSwitcherItem] = []
        var rest: [QuickSwitcherItem] = []
        for item in items {
            if (item.category == .tab || item.category == .subagent), item.needsAttention {
                waiting.append(item)
            } else {
                rest.append(item)
            }
        }
        return waiting + rest
    }

    private static func scoreItem(_ item: QuickSwitcherItem, tokens: [String]) -> Int? {
        let titleLower = item.title.lowercased()
        let subtitleLower = (item.subtitle ?? "").lowercased()
        let keywordWords = item.keywords
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        var total = 0
        for token in tokens {
            var bestTokenScore: Int?
            if let t = fuzzyScore(query: token, target: titleLower) {
                bestTokenScore = max(bestTokenScore ?? Int.min, t * 3)
            }
            if let s = fuzzyScore(query: token, target: subtitleLower) {
                bestTokenScore = max(bestTokenScore ?? Int.min, s * 2)
            }
            for kw in keywordWords {
                if let k = fuzzyScore(query: token, target: kw) {
                    bestTokenScore = max(bestTokenScore ?? Int.min, k)
                }
            }

            guard let matched = bestTokenScore else { return nil }
            total += matched
        }

        if item.needsAttention {
            total += 45
        } else if item.indicator == .tab(.running) || item.indicator == .subagent(.running) {
            total += 20
        }
        switch item.category {
        case .tab: total += 24
        case .subagent: total += item.isFinishedSubagent ? 4 : 18
        case .launch: total += 12
        case .command: total += 8
        }
        return total
    }

    /// Subsequence fuzzy scorer favoring exact prefixes, contiguous runs, and word boundaries.
    public static func fuzzyScore(query: String, target: String) -> Int? {
        guard !query.isEmpty, !target.isEmpty else { return nil }
        if target == query { return 200 }
        if target.hasPrefix(query) { return 150 + min(query.count * 4, 40) }

        // Check all substring occurrences so a later word-boundary match beats an earlier mid-word hit.
        var searchStart = target.startIndex
        var foundSubstring = false
        var foundBoundary = false
        while let range = target.range(of: query, range: searchStart ..< target.endIndex) {
            foundSubstring = true
            let isBoundary = range.lowerBound == target.startIndex
                || isWordSeparator(target[target.index(before: range.lowerBound)])
            if isBoundary {
                foundBoundary = true
                break
            }
            searchStart = target.index(after: range.lowerBound)
        }
        if foundSubstring {
            return (foundBoundary ? 120 : 85) + min(query.count * 3, 30)
        }

        let qChars = Array(query)
        let tChars = Array(target)
        var qi = 0
        var score = 0
        var consecutive = 0
        var lastMatchIndex = -2

        for ti in 0 ..< tChars.count where qi < qChars.count {
            if tChars[ti] == qChars[qi] {
                score += 12
                if ti == lastMatchIndex + 1 {
                    consecutive += 1
                    score += consecutive * 8
                } else {
                    consecutive = 0
                }
                if ti == 0 || isWordSeparator(tChars[ti - 1]) {
                    score += 16
                }
                lastMatchIndex = ti
                qi += 1
            }
        }

        guard qi == qChars.count else { return nil }
        return max(1, score - min(40, (tChars.count - qChars.count) / 4))
    }

    private static func isWordSeparator(_ ch: Character) -> Bool {
        ch == " " || ch == "-" || ch == "_" || ch == "/" || ch == "." || ch == "·" || ch == ":"
    }
}
