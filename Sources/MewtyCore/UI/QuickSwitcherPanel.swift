import AppKit
import Foundation

// MARK: - Command Palette & Quick Switcher Model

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
    case closeActiveTab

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
        case .closeActiveTab: "Close Active Tab"
        }
    }

    public var subtitle: String {
        switch self {
        case .nextWaitingTab: "Focus next tab or subagent waiting for input"
        case .toggleSubagentTree: "Expand or collapse subagents under the active tab"
        case .toggleSidebar: "Hide or show the conversation rail"
        case .toggleInbox: "Filter sidebar to attention & running tabs"
        case .toggleDetailsPanel: "Show or hide right-side Info & Prompts inspector"
        case .clearScreen: "Ghostty clear_screen on active terminal"
        case .reloadConfig: "Hot-reload Ghostty config, Mewty settings & themes"
        case .openSettings: "Configure shell, agents, view & appearance"
        case .openThemes: "Browse and switch Otty color themes"
        case .increaseFontSize: "Zoom active terminal font larger"
        case .decreaseFontSize: "Zoom active terminal font smaller"
        case .resetFontSize: "Restore configured terminal font size"
        case .toggleFullScreen: "Enter or exit macOS native full screen"
        case .closeActiveTab: "Terminate and close the active tab"
        }
    }

    public var shortcutHint: String? {
        switch self {
        case .nextWaitingTab: "⌘⇧U"
        case .toggleSubagentTree: "⌘⇧E"
        case .toggleSidebar: "⌘\\"
        case .toggleInbox: "⌘⇧I"
        case .toggleDetailsPanel: "⌘⇧R"
        case .clearScreen: "⌘K"
        case .reloadConfig: "⌘⇧,"
        case .openSettings: "⌘,"
        case .openThemes: nil
        case .increaseFontSize: "⌘+"
        case .decreaseFontSize: "⌘-"
        case .resetFontSize: "⌘0"
        case .toggleFullScreen: "⌘⌃F"
        case .closeActiveTab: "⌘W"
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
        case .openThemes: "themes colors appearance palette otty"
        case .increaseFontSize: "font zoom bigger larger increase"
        case .decreaseFontSize: "font zoom smaller decrease"
        case .resetFontSize: "font zoom reset default size"
        case .toggleFullScreen: "fullscreen window maximize"
        case .closeActiveTab: "close tab kill exit"
        }
    }
}

public enum QuickSwitcherAction: Equatable, Sendable {
    case selectTab(UUID)
    case selectSubagent(tabID: UUID, subagentID: String)
    case launchTab(TabLaunchProfile)
    case runCommand(PaletteCommand)
}

public struct QuickSwitcherItem: Identifiable, Equatable, Sendable {
    public enum Category: Int, Equatable, Sendable {
        case tab = 0
        case subagent = 1
        case launch = 2
        case command = 3
    }

    public let id: String
    public let title: String
    public let subtitle: String?
    public let category: Category
    public let status: AgentStatus?
    public let isFinished: Bool
    public let isError: Bool
    public let symbolName: String?
    public let shortcutHint: String?
    public let keywords: String
    public let action: QuickSwitcherAction

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        category: Category,
        status: AgentStatus? = nil,
        isFinished: Bool = false,
        isError: Bool = false,
        symbolName: String? = nil,
        shortcutHint: String? = nil,
        keywords: String = "",
        action: QuickSwitcherAction
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.status = status
        self.isFinished = isFinished
        self.isError = isError
        self.symbolName = symbolName
        self.shortcutHint = shortcutHint
        self.keywords = keywords
        self.action = action
    }
}

// MARK: - Pure Fuzzy Search & Ranking Engine

/// Stateless, zero-allocation-friendly fuzzy search engine powering `QuickSwitcherPanel` (`⌘⇧P`).
///
/// Supports:
/// - `!` prefix (or `status:waiting`): filters exclusively to waiting-for-input tabs & subagents
/// - `>` prefix: Command Palette mode (filters exclusively to commands & agent launchers)
/// - Word-boundary + subsequence fuzzy matching across tabs, subagents, launchers, and Ghostty commands
public enum QuickSwitcherSearchEngine {
    public static func buildCatalog(
        snapshots: [TabSnapshot],
        defaultAgent: AgentKind = .claude
    ) -> [QuickSwitcherItem] {
        var items: [QuickSwitcherItem] = []

        // 1. Open Tabs & their Subagents
        for (index, snapshot) in snapshots.enumerated() {
            let slotHint: String?
            if index < 8 {
                slotHint = "⌘\(index + 1)"
            } else if index == snapshots.count - 1 {
                slotHint = "⌘9"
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
            subParts.append(abbreviateHome(snapshot.workingDirectory))

            items.append(QuickSwitcherItem(
                id: "tab:\(snapshot.id.uuidString)",
                title: snapshot.displayTitle,
                subtitle: subParts.joined(separator: " · "),
                category: .tab,
                status: snapshot.status,
                isFinished: false,
                isError: false,
                shortcutHint: slotHint,
                keywords: "\(snapshot.projectName) \(snapshot.agentKind.displayName) \(snapshot.workingDirectory) \(snapshot.gitBranch ?? "") \(statusTag) \(snapshot.latestNotification ?? "")",
                action: .selectTab(snapshot.id)
            ))

            for treeItem in snapshot.subagents.flattenedTreeItems() {
                let sub = treeItem.node
                let subStatusTag: String
                if sub.isError {
                    subStatusTag = "error failed done"
                } else if sub.isFinished {
                    subStatusTag = "done idle finished"
                } else {
                    switch sub.status {
                    case .waitingInput: subStatusTag = "waiting attention input"
                    case .running: subStatusTag = "running working active"
                    case .idle: subStatusTag = "idle"
                    }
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
                    status: sub.status,
                    isFinished: sub.isFinished,
                    isError: sub.isError,
                    shortcutHint: nil,
                    keywords: "subagent \(sub.name) \(sub.task ?? "") \(sub.activity ?? "") \(snapshot.displayTitle) \(snapshot.projectName) \(subStatusTag)",
                    action: .selectSubagent(tabID: snapshot.id, subagentID: sub.id)
                ))
            }
        }

        // 2. Direct Agent & Shell Launchers
        let orderedAgents: [AgentKind] = [defaultAgent] + [AgentKind.claude, .codex, .pi, .agy].filter { $0 != defaultAgent }
        for agent in orderedAgents {
            let isDefault = (agent == defaultAgent)
            let name = agent.displayName.capitalized
            items.append(QuickSwitcherItem(
                id: "launch:\(agent.rawValue)",
                title: "New \(name) Tab",
                subtitle: "Launch \(agent.displayName) coding agent in active directory",
                category: .launch,
                symbolName: "sparkles",
                shortcutHint: isDefault ? "⌘⇧T" : nil,
                keywords: "new launch start open agent \(agent.displayName) \(name)",
                action: .launchTab(.agent(agent))
            ))
        }
        items.append(QuickSwitcherItem(
            id: "launch:shell",
            title: "New Shell Tab",
            subtitle: "Open a new terminal tab",
            category: .launch,
            symbolName: "terminal",
            shortcutHint: "⌘T",
            keywords: "new launch shell terminal zsh bash tab",
            action: .launchTab(.shell())
        ))

        // 3. Ghostty & Mewty Commands
        for cmd in PaletteCommand.allCases {
            items.append(QuickSwitcherItem(
                id: "cmd:\(cmd.rawValue)",
                title: cmd.title,
                subtitle: cmd.subtitle,
                category: .command,
                symbolName: cmd.symbolName,
                shortcutHint: cmd.shortcutHint,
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

        // Parse optional prefix mode:
        // `!` -> waiting-for-input tabs & subagents only
        // `>` -> commands & launchers only (Command Palette mode)
        var waitingOnly = false
        var commandsOnly = false
        var effectiveQuery = trimmed

        if effectiveQuery.hasPrefix("!") {
            waitingOnly = true
            effectiveQuery = String(effectiveQuery.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if effectiveQuery.hasPrefix(">") {
            commandsOnly = true
            effectiveQuery = String(effectiveQuery.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if effectiveQuery.lowercased().hasPrefix("status:waiting") {
            waitingOnly = true
            effectiveQuery = String(effectiveQuery.dropFirst("status:waiting".count)).trimmingCharacters(in: .whitespaces)
        }

        let pool = items.filter { item in
            if waitingOnly {
                guard item.category == .tab || item.category == .subagent else { return false }
                return !item.isFinished && item.status == .waitingInput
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
        // Surface waiting items at the very top while keeping natural order within each bucket.
        var waiting: [QuickSwitcherItem] = []
        var rest: [QuickSwitcherItem] = []
        for item in items {
            if (item.category == .tab || item.category == .subagent),
               !item.isFinished,
               item.status == .waitingInput
            {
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
        let keywordsLower = item.keywords.lowercased()

        var total = 0
        for token in tokens {
            let titleScore = fuzzyScore(query: token, target: titleLower)
            let subtitleScore = fuzzyScore(query: token, target: subtitleLower)
            let keywordScore = fuzzyScore(query: token, target: keywordsLower)

            let bestTokenScore: Int?
            if let t = titleScore {
                bestTokenScore = t * 3
            } else if let s = subtitleScore {
                bestTokenScore = s * 2
            } else if let k = keywordScore {
                bestTokenScore = k
            } else {
                bestTokenScore = nil
            }

            guard let matched = bestTokenScore else { return nil }
            total += matched
        }

        // Priority tie-breakers: waiting > active tabs > active subagents > launchers > commands.
        if !item.isFinished && item.status == .waitingInput {
            total += 45
        } else if !item.isFinished && item.status == .running {
            total += 20
        }
        switch item.category {
        case .tab: total += 24
        case .subagent: total += item.isFinished ? 4 : 18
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
        if let range = target.range(of: query) {
            let isBoundary = range.lowerBound == target.startIndex
                || isWordSeparator(target[target.index(before: range.lowerBound)])
            return (isBoundary ? 120 : 85) + min(query.count * 3, 30)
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
        return max(1, score - (tChars.count - qChars.count) / 4)
    }

    private static func isWordSeparator(_ ch: Character) -> Bool {
        ch == " " || ch == "-" || ch == "_" || ch == "/" || ch == "." || ch == "·" || ch == ":"
    }

    private static func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

// MARK: - Borderless Floating Palette Panel & Row View

@MainActor
private final class PaletteFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class PaletteFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class QuickSwitcherRowView: NSView {
    let item: QuickSwitcherItem
    private let onActivate: (QuickSwitcherItem) -> Void
    private var theme: MewtyTheme
    private var isSelected: Bool
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private let dotView = NSView()
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")
    private let shortcutField = NSTextField(labelWithString: "")

    init(
        item: QuickSwitcherItem,
        isSelected: Bool,
        theme: MewtyTheme,
        onActivate: @escaping (QuickSwitcherItem) -> Void
    ) {
        self.item = item
        self.isSelected = isSelected
        self.theme = theme
        self.onActivate = onActivate
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.stringValue = item.title
        titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false

        subtitleField.stringValue = item.subtitle ?? ""
        subtitleField.font = NSFont.systemFont(ofSize: 10.8, weight: .regular)
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleField.isHidden = (item.subtitle?.isEmpty ?? true)
        subtitleField.translatesAutoresizingMaskIntoConstraints = false

        shortcutField.stringValue = item.shortcutHint ?? ""
        shortcutField.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        shortcutField.alignment = .right
        shortcutField.setContentHuggingPriority(.required, for: .horizontal)
        shortcutField.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutField.isHidden = (item.shortcutHint?.isEmpty ?? true)
        shortcutField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(iconView)
        addSubview(titleField)
        addSubview(subtitleField)
        addSubview(shortcutField)

        let usesDot = (item.category == .tab || item.category == .subagent)
        dotView.isHidden = !usesDot
        iconView.isHidden = usesDot

        if let symbol = item.symbolName {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.title)?
                .withSymbolConfiguration(cfg)
        }

        let leadingIndent: CGFloat = item.category == .subagent ? 22 : 12
        let hasSubtitle = !(item.subtitle?.isEmpty ?? true)

        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: hasSubtitle ? 40 : 32),

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingIndent),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingIndent + 16),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: shortcutField.leadingAnchor, constant: -10),

            shortcutField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            shortcutField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]

        if hasSubtitle {
            constraints.append(contentsOf: [
                titleField.topAnchor.constraint(equalTo: topAnchor, constant: 5),
                subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
                subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
                subtitleField.trailingAnchor.constraint(lessThanOrEqualTo: shortcutField.leadingAnchor, constant: -10),
            ])
        } else {
            constraints.append(titleField.centerYAnchor.constraint(equalTo: centerYAnchor))
        }

        NSLayoutConstraint.activate(constraints)
        applyStyle()
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        applyStyle()
    }

    private func applyStyle() {
        if isSelected {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            titleField.textColor = theme.tabActiveForeground.nsColor
            subtitleField.textColor = theme.tabActiveForeground.withAlpha(0.62).nsColor
            shortcutField.textColor = theme.tabActiveForeground.withAlpha(0.58).nsColor
            iconView.contentTintColor = theme.accent.nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            titleField.textColor = theme.foreground.withAlpha(0.92).nsColor
            subtitleField.textColor = theme.secondary.nsColor
            shortcutField.textColor = theme.tertiary.nsColor
            iconView.contentTintColor = theme.secondary.nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            titleField.textColor = theme.foreground.withAlpha(item.isFinished ? 0.62 : 0.88).nsColor
            subtitleField.textColor = theme.tertiary.nsColor
            shortcutField.textColor = theme.tertiary.withAlpha(0.85).nsColor
            iconView.contentTintColor = theme.secondary.withAlpha(0.82).nsColor
        }

        if let status = item.status {
            let dotColor: NSColor
            if item.isError {
                dotColor = theme.danger.withAlpha(0.92).nsColor
            } else if item.isFinished {
                dotColor = theme.tertiary.withAlpha(0.45).nsColor
            } else {
                dotColor = theme.statusColor(for: status)
            }
            dotView.layer?.backgroundColor = dotColor.cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onActivate(item)
    }
}

// MARK: - QuickSwitcherPanel Controller (⌘⇧P Command Palette & Quick Switcher)

/// Minimalist borderless floating `NSPanel` combining Ghostty's Command Palette (`⌘⇧P`)
/// with Mewty's multi-agent Tab / Subagent Quick Switcher and direct Agent launcher.
@MainActor
public final class QuickSwitcherPanel: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private static let panelWidth: CGFloat = 540
    private static let maxResultsHeight: CGFloat = 310

    public var onSelectAction: ((QuickSwitcherAction) -> Void)?
    public var onDismiss: (() -> Void)?

    public var isVisible: Bool {
        panel.isVisible
    }

    public private(set) var filteredItems: [QuickSwitcherItem] = []
    public private(set) var selectedIndex: Int = 0

    private let panel: PaletteFloatingPanel
    private let backdrop = NSVisualEffectView()
    private let tintOverlay = NSView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let topDivider = NSView()
    private let scrollView = NSScrollView()
    private let documentView = PaletteFlippedView()
    private let resultsStack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No matching tabs, subagents, or commands")
    private let bottomDivider = NSView()
    private let footerLabel = NSTextField(labelWithString: "↑↓ Navigate   ↵ Open   ! Waiting   > Commands   Esc Close")

    private var catalog: [QuickSwitcherItem] = []
    private var rowViews: [QuickSwitcherRowView] = []
    private var theme: MewtyTheme
    private weak var parentWindow: NSWindow?

    public init(theme: MewtyTheme = ThemeManager.shared.activeTheme) {
        self.theme = theme
        self.panel = PaletteFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 390),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        setupPanel()
        applyTheme(theme)
    }

    private func setupPanel() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 390))
        root.wantsLayer = true
        root.layer?.cornerRadius = 12
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1

        backdrop.blendingMode = .behindWindow
        backdrop.material = .popover
        backdrop.state = .active
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(backdrop)

        tintOverlay.wantsLayer = true
        tintOverlay.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tintOverlay)

        let searchCfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")?
            .withSymbolConfiguration(searchCfg)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(searchField)

        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topDivider)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        resultsStack.orientation = .vertical
        resultsStack.alignment = .leading
        resultsStack.spacing = 2
        resultsStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(resultsStack)

        emptyLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(emptyLabel)

        bottomDivider.wantsLayer = true
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomDivider)

        footerLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        footerLabel.alignment = .center
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footerLabel)

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: root.topAnchor),
            backdrop.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            tintOverlay.topAnchor.constraint(equalTo: root.topAnchor),
            tintOverlay.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            searchIcon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            searchIcon.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            searchIcon.widthAnchor.constraint(equalToConstant: 16),
            searchIcon.heightAnchor.constraint(equalToConstant: 16),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            searchField.centerYAnchor.constraint(equalTo: searchIcon.centerYAnchor),

            topDivider.topAnchor.constraint(equalTo: root.topAnchor, constant: 48),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -6),

            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            resultsStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            resultsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            resultsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8),
            resultsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -26),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),

            footerLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            footerLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            footerLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
        ])

        panel.contentView = root
    }

    public func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        panel.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        panel.contentView?.layer?.borderColor = theme.panelBorder.cgColor
        tintOverlay.layer?.backgroundColor = theme.panelBackground.withAlpha(theme.isDark ? 0.86 : 0.90).cgColor
        topDivider.layer?.backgroundColor = theme.panelBorder.cgColor
        bottomDivider.layer?.backgroundColor = theme.panelBorder.cgColor

        searchIcon.contentTintColor = theme.secondary.nsColor
        searchField.textColor = theme.foreground.nsColor
        searchField.placeholderAttributedString = NSAttributedString(
            string: "Switch tabs, subagents, launch agents, or run commands…",
            attributes: [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .regular),
                .foregroundColor: theme.tertiary.nsColor,
            ]
        )
        emptyLabel.textColor = theme.tertiary.nsColor
        footerLabel.textColor = theme.tertiary.nsColor

        if panel.isVisible {
            rebuildRows()
        }
    }

    /// Presents (or refreshes) the Command Palette centered in the upper third of `parentWindow`.
    public func present(
        snapshots: [TabSnapshot],
        defaultAgent: AgentKind,
        theme: MewtyTheme,
        in parentWindow: NSWindow,
        initialQuery: String = ""
    ) {
        self.parentWindow = parentWindow
        applyTheme(theme)
        catalog = QuickSwitcherSearchEngine.buildCatalog(
            snapshots: snapshots,
            defaultAgent: defaultAgent
        )
        searchField.stringValue = initialQuery
        applyQuery(initialQuery)

        let pFrame = parentWindow.frame
        let height = desiredPanelHeight()
        let x = round(pFrame.midX - Self.panelWidth / 2)
        let y = round(pFrame.maxY - min(max(pFrame.height * 0.16, 72), 140) - height)
        panel.setFrame(NSRect(x: x, y: y, width: Self.panelWidth, height: height), display: true)

        if parentWindow.isVisible {
            if panel.parent !== parentWindow {
                panel.parent?.removeChildWindow(panel)
                parentWindow.addChildWindow(panel, ordered: .above)
            }
        } else if let existingParent = panel.parent {
            existingParent.removeChildWindow(panel)
        }

        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: initialQuery.utf16.count, length: 0)
        }
    }

    public func dismiss() {
        guard panel.isVisible else { return }
        if let parent = panel.parent {
            parent.removeChildWindow(panel)
        }
        panel.orderOut(nil)
        parentWindow?.makeKey()
        onDismiss?()
    }

    public func applyQuery(_ query: String) {
        filteredItems = QuickSwitcherSearchEngine.filter(items: catalog, query: query)
        selectedIndex = 0
        rebuildRows()
        resizePanelHeightForCurrentResults()
    }

    public func moveSelection(by delta: Int) {
        guard !filteredItems.isEmpty else { return }
        let count = filteredItems.count
        selectedIndex = (selectedIndex + delta % count + count) % count
        updateSelectionHighlight()
        scrollSelectedRowIntoView()
    }

    public func confirmSelection() {
        guard selectedIndex >= 0, selectedIndex < filteredItems.count else {
            dismiss()
            return
        }
        let chosen = filteredItems[selectedIndex]
        activateItem(chosen)
    }

    // MARK: - NSTextFieldDelegate & Keyboard Navigation

    public func controlTextDidChange(_: Notification) {
        applyQuery(searchField.stringValue)
    }

    public func control(
        _: NSControl,
        textView _: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            confirmSelection()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }

    // MARK: - NSWindowDelegate

    public func windowDidResignKey(_: Notification) {
        dismiss()
    }

    // MARK: - Private Rendering

    private func rebuildRows() {
        for subview in resultsStack.arrangedSubviews {
            resultsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        rowViews.removeAll(keepingCapacity: true)

        emptyLabel.isHidden = !filteredItems.isEmpty
        for (idx, item) in filteredItems.enumerated() {
            let row = QuickSwitcherRowView(
                item: item,
                isSelected: idx == selectedIndex,
                theme: theme
            ) { [weak self] clicked in
                self?.activateItem(clicked)
            }
            resultsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: resultsStack.widthAnchor).isActive = true
            rowViews.append(row)
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func updateSelectionHighlight() {
        for (idx, row) in rowViews.enumerated() {
            row.setSelected(idx == selectedIndex)
        }
    }

    private func scrollSelectedRowIntoView() {
        guard selectedIndex >= 0, selectedIndex < rowViews.count else { return }
        rowViews[selectedIndex].scrollToVisible(rowViews[selectedIndex].bounds)
    }

    private func activateItem(_ item: QuickSwitcherItem) {
        dismiss()
        onSelectAction?(item.action)
    }

    private func desiredPanelHeight() -> CGFloat {
        let chromeHeight: CGFloat = 48 + 12 + 27 // search bar + margins + footer
        guard !filteredItems.isEmpty else { return chromeHeight + 84 }
        let estimatedRows = filteredItems.reduce(into: CGFloat(0)) { total, item in
            let rowH: CGFloat = (item.subtitle?.isEmpty ?? true) ? 32 : 40
            total += rowH + 2
        }
        let contentH = min(max(estimatedRows, 44), Self.maxResultsHeight)
        return chromeHeight + contentH
    }

    private func resizePanelHeightForCurrentResults() {
        guard panel.isVisible else { return }
        let newHeight = desiredPanelHeight()
        var frame = panel.frame
        let topY = frame.maxY
        frame.size.height = newHeight
        frame.origin.y = topY - newHeight
        panel.setFrame(frame, display: true)
    }
}
