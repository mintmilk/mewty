import Foundation

// MARK: - Command Palette & Quick Switcher Domain Models

public enum PaletteCommand: String, CaseIterable, Equatable, Sendable {
    public struct Descriptor: Sendable {
        public let title: String
        public let subtitle: String
        public let shortcut: Shortcut?
        public let symbolName: String
        public let keywords: String
        public let selectorName: String
        public let opensSettings: Bool
        public let requiresActiveGroup: Bool

        public var selector: Selector { Selector(selectorName) }
    }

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

    /// Single source of truth for command title, subtitle, shortcut, SF Symbol, search keywords,
    /// AppKit responder-chain selector, and availability requirements across Menus, Command Palette,
    /// and Settings Shortcuts.
    public var descriptor: Descriptor {
        switch self {
        case .nextWaitingTab:
            Descriptor(
                title: "Next Tab Needing Attention",
                subtitle: "Jump to the next tab or subagent that needs attention",
                shortcut: .nextWaitingTab,
                symbolName: "bell.badge",
                keywords: "needs attention unread waiting input permission notification next",
                selectorName: "selectNextWaitingTab:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .toggleSubagentTree:
            Descriptor(
                title: "Toggle Subagent Tree",
                subtitle: "Expand or collapse subagents under the active tab",
                shortcut: .toggleSubagentTree,
                symbolName: "list.bullet.indent",
                keywords: "subagent tree expand collapse fold children",
                selectorName: "toggleSubagentTree:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .toggleSidebar:
            Descriptor(
                title: "Toggle Left Sidebar",
                subtitle: "Show or hide the conversation tabs rail",
                shortcut: .toggleSidebar,
                symbolName: "sidebar.left",
                keywords: "sidebar rail hide show fullscreen zen",
                selectorName: "toggleTabRail:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .toggleInbox:
            Descriptor(
                title: "Toggle Inbox",
                subtitle: "Filter sidebar to tabs needing attention or unread",
                shortcut: .toggleInbox,
                symbolName: "tray",
                keywords: "inbox notifications unread needs attention filter",
                selectorName: "toggleInbox:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .toggleDetailsPanel:
            Descriptor(
                title: "Toggle Details Panel",
                subtitle: "Show or hide right-side Info & Prompts inspector",
                shortcut: .toggleDetailsPanel,
                symbolName: "sidebar.right",
                keywords: "details inspector info prompts right panel",
                selectorName: "toggleDetailsPanel:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .clearScreen:
            Descriptor(
                title: "Clear Screen",
                subtitle: "Ghostty native clear_screen on active surface",
                shortcut: .clearScreen,
                symbolName: "sparkles",
                keywords: "clear screen scrollback reset ghostty",
                selectorName: "clearScreen:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .reloadConfig:
            Descriptor(
                title: "Reload Configuration",
                subtitle: "Hot-reload Ghostty config and Mewty settings",
                shortcut: .reloadConfiguration,
                symbolName: "arrow.clockwise",
                keywords: "reload config ghostty settings refresh",
                selectorName: "reloadConfiguration:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .openSettings:
            Descriptor(
                title: "Open Settings",
                subtitle: "Open Mewty Settings window",
                shortcut: .openSettings,
                symbolName: "gearshape",
                keywords: "settings preferences config",
                selectorName: "openGeneralSettings:",
                opensSettings: true,
                requiresActiveGroup: false
            )
        case .openThemes:
            Descriptor(
                title: "Appearance & Themes",
                subtitle: "Switch between One Dark and Ink Mist",
                shortcut: nil,
                symbolName: "paintpalette",
                keywords: "themes colors appearance one dark ink mist",
                selectorName: "openAppearanceSettings:",
                opensSettings: true,
                requiresActiveGroup: false
            )
        case .increaseFontSize:
            Descriptor(
                title: "Increase Font Size",
                subtitle: "Zoom active terminal font larger",
                shortcut: .increaseFontSize,
                symbolName: "plus.magnifyingglass",
                keywords: "font zoom bigger larger increase",
                selectorName: "increaseFontSize:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .decreaseFontSize:
            Descriptor(
                title: "Decrease Font Size",
                subtitle: "Zoom active terminal font smaller",
                shortcut: .decreaseFontSize,
                symbolName: "minus.magnifyingglass",
                keywords: "font zoom smaller decrease",
                selectorName: "decreaseFontSize:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .resetFontSize:
            Descriptor(
                title: "Reset Font Size",
                subtitle: "Restore configured terminal font size",
                shortcut: .resetFontSize,
                symbolName: "textformat.size",
                keywords: "font zoom reset default size",
                selectorName: "resetFontSize:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .toggleFullScreen:
            Descriptor(
                title: "Toggle Full Screen",
                subtitle: "Enter or exit native macOS full screen",
                shortcut: .toggleFullScreen,
                symbolName: "arrow.up.left.and.arrow.down.right",
                keywords: "fullscreen window maximize",
                selectorName: "toggleWindowFullScreen:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .newGroup:
            Descriptor(
                title: "New Group",
                subtitle: "Put the active tab into a group of its own",
                shortcut: nil,
                symbolName: "folder.badge.plus",
                keywords: "group tabs organize create",
                selectorName: "createGroupForActiveTab:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        case .removeFromGroup:
            Descriptor(
                title: "Remove from Group",
                subtitle: "Take the active tab out of its group",
                shortcut: nil,
                symbolName: "folder.badge.minus",
                keywords: "group ungroup tabs organize leave",
                selectorName: "removeActiveTabFromGroup:",
                opensSettings: false,
                requiresActiveGroup: true
            )
        case .closeActiveTab:
            Descriptor(
                title: "Close Active Tab",
                subtitle: "Terminate and close the active tab",
                shortcut: .closeTab,
                symbolName: "xmark.circle",
                keywords: "close tab kill exit",
                selectorName: "closeActiveTab:",
                opensSettings: false,
                requiresActiveGroup: false
            )
        }
    }

    /// Whether it leads to another window, which keeps the keyboard.
    var opensSettings: Bool { descriptor.opensSettings }

    public var title: String { descriptor.title }
    public var subtitle: String { descriptor.subtitle }
    public var shortcut: Shortcut? { descriptor.shortcut }
    public var symbolName: String { descriptor.symbolName }
    public var keywords: String { descriptor.keywords }
    public var selector: Selector { descriptor.selector }

    public func isAvailable(hasActiveGroup: Bool) -> Bool {
        !descriptor.requiresActiveGroup || hasActiveGroup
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

    /// The unified ~6 pt status dot shown beside a tab or subagent; launchers and commands have none.
    public enum Indicator: Equatable, Sendable {
        case tab(StatusDotTone)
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
    /// Attention priority for `!` Needs Attention ordering (nil when not needing attention).
    public let attentionPriority: TabAttentionState.Priority?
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
        attentionPriority: TabAttentionState.Priority? = nil,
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
        self.attentionPriority = attentionPriority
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
            let slot = index + 1
            let tabTone = StatusDotPresentation.forTab(snapshot)
            let statusTag: String = switch tabTone {
            case .attention: "waiting attention needs attention input"
            case .running: "running working active"
            case .waitingBackground: "background waiting running active"
            case .completed: snapshot.hasUnreadNotification ? "completed unread attention needs attention" : "completed done ready"
            case .neutral: snapshot.hasUnreadNotification ? "idle unread attention needs attention" : "idle ready"
            }
            // Evaluate only the tab's own attention here; subagents have their own palette rows.
            let tabOwnAttention = TabAttention.evaluate(
                status: snapshot.status,
                latestNotification: snapshot.latestNotification,
                hasUnreadNotification: snapshot.hasUnreadNotification,
                subagents: []
            )
            let tabNeedsAttentionItself = (tabOwnAttention != nil)
            let tabAttentionPriority = tabOwnAttention?.priority
            var subParts: [String] = []
            if snapshot.agentKind != .shell {
                subParts.append(snapshot.agentKind.displayName)
            } else if let ssh = snapshot.sshConnection {
                subParts.append("SSH")
                if ssh.displayTarget != snapshot.displayTitle {
                    subParts.append(ssh.displayTarget)
                }
            }
            if let branch = snapshot.gitBranch, !branch.isEmpty, !snapshot.isSSHActive {
                subParts.append(branch)
            }
            subParts.append(PathUtils.abbreviateHome(snapshot.workingDirectory))

            let tabSymbolName: String? = (snapshot.isSSHActive && tabTone == .neutral) ? "server.rack" : nil
            let sshKeywords: String = if snapshot.isSSHActive, let ssh = snapshot.sshConnection {
                " ssh remote \(ssh.host) \(ssh.user ?? "")"
            } else {
                ""
            }

            items.append(QuickSwitcherItem(
                id: "tab:\(snapshot.id.uuidString)",
                title: snapshot.displayTitle,
                subtitle: subParts.joined(separator: " · "),
                category: .tab,
                agentKind: snapshot.agentKind,
                indicator: .tab(tabTone),
                needsAttention: tabNeedsAttentionItself,
                attentionPriority: tabAttentionPriority,
                symbolName: tabSymbolName,
                shortcutHint: KeyCombination.tabSlots.contains(slot) ? KeyCombination.goToTab(slot).description : nil,
                keywords: "\(snapshot.projectName) \(snapshot.agentTitle ?? "") \(snapshot.agentKind.displayName) \(snapshot.agentKind.displayTitle) \(snapshot.workingDirectory) \(snapshot.gitBranch ?? "") \(statusTag) \(snapshot.latestNotification ?? "")\(sshKeywords)",
                action: .selectTab(snapshot.id)
            ))

            for sub in snapshot.subagents.inOrder {
                let subStatusTag = switch sub.state {
                case .running: "running working active"
                case .waitingInput: "waiting attention needs attention input"
                case .done: "done completed finished"
                case .failed: "error failed attention needs attention"
                }
                let subDetail = [snapshot.displayTitle, sub.displayDetail]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")

                let subAttention = TabAttention.evaluate(
                    status: .idle,
                    latestNotification: nil,
                    hasUnreadNotification: false,
                    subagents: [sub]
                )

                items.append(QuickSwitcherItem(
                    id: "sub:\(snapshot.id.uuidString):\(sub.id)",
                    title: sub.name,
                    subtitle: subDetail,
                    category: .subagent,
                    agentKind: snapshot.agentKind,
                    indicator: .subagent(sub.state),
                    needsAttention: subAttention != nil,
                    attentionPriority: subAttention?.priority,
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
                subtitle: "Launch a new \(agent.displayName) coding agent tab",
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

        for cmd in PaletteCommand.allCases where cmd.isAvailable(hasActiveGroup: activeGroup != nil) {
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
        var attention: [(item: QuickSwitcherItem, priority: TabAttentionState.Priority, originalIndex: Int)] = []
        var rest: [QuickSwitcherItem] = []
        for (idx, item) in items.enumerated() {
            if (item.category == .tab || item.category == .subagent), item.needsAttention {
                let priority = item.attentionPriority ?? .unread
                attention.append((item, priority, idx))
            } else {
                rest.append(item)
            }
        }
        attention.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.originalIndex < rhs.originalIndex
        }
        return attention.map(\.item) + rest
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
        } else if item.indicator == .tab(.waitingBackground) {
            total += 15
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
