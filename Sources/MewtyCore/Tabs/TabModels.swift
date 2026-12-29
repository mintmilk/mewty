import Darwin
import Foundation

public enum AgentKind: String, CaseIterable, Equatable, Sendable {
    case shell
    case claude
    case codex
    case pi
    case agy

    /// Canonical list of supported coding agents (excluding plain `.shell`).
    public static let codingAgents: [AgentKind] = [.claude, .codex, .pi, .agy]

    /// Returns `codingAgents` with `defaultFirst` moved to the front when it is a coding agent.
    public static func orderedCodingAgents(defaultFirst: AgentKind) -> [AgentKind] {
        guard codingAgents.contains(defaultFirst) else { return codingAgents }
        return [defaultFirst] + codingAgents.filter { $0 != defaultFirst }
    }

    public var cliName: String? {
        switch self {
        case .shell: nil
        case .claude: "claude"
        case .codex: "codex"
        case .pi: "pi"
        case .agy: "agy"
        }
    }

    public var displayName: String {
        switch self {
        case .shell: "shell"
        case .claude: "claude"
        case .codex: "codex"
        case .pi: "pi"
        case .agy: "agy"
        }
    }

    /// Canonical user-facing title shared across Settings, menus, notifications, and command palette.
    public var displayTitle: String {
        switch self {
        case .shell: "Shell"
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .pi: "Pi"
        case .agy: "Agy"
        }
    }
}

/// Three-state indicator matching Mewty's semaphore aesthetics:
/// running (yellow, slow breathing), idle/done (green for completed agents; quiet gray for plain shell),
/// waitingInput (red, needs user intervention).
public enum AgentStatus: String, Equatable, Sendable {
    case idle
    case running
    case waitingInput
}

public enum PromptSource: String, Equatable, Sendable {
    case transcript
}

/// A historical user prompt recorded from an agent's JSONL transcript for the right Details Panel's
/// Prompts tab, enabling one-click quick jump inside the terminal scrollback.
public struct PromptHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public var text: String
    public var preview: String
    public var timestamp: Date
    public var source: PromptSource
    public var anchorRow: UInt?
    public var agentKind: AgentKind

    public init(
        id: String = UUID().uuidString,
        text: String,
        preview: String? = nil,
        timestamp: Date = Date(),
        source: PromptSource = .transcript,
        anchorRow: UInt? = nil,
        agentKind: AgentKind = .shell
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.text = cleaned
        self.preview = preview ?? Self.makePreview(from: cleaned)
        self.timestamp = timestamp
        self.source = source
        self.anchorRow = anchorRow
        self.agentKind = agentKind
    }

    public static func makePreview(from raw: String, maxLength: Int = 140) -> String {
        StringSanitizers.collapseWhitespace(raw, maxLength: maxLength)
    }

    /// Clean single-line needle suited for Ghostty's native `search:` binding action.
    public var searchNeedle: String {
        searchNeedles.first ?? ""
    }

    /// Ordered fallback search needles capped by terminal display column width (accounting for
    /// 2-cell CJK/Emoji glyphs) so prompts wrapped inside narrow panes or boxed TUI bubbles still
    /// match reliably via Ghostty's scrollback search.
    public var searchNeedles: [String] {
        Self.makeSearchNeedles(from: text, fallback: preview)
    }

    /// Builds ordered display-column-capped search needles (`[48, 26, 14]` terminal columns)
    /// shared by both prompt and subagent scrollback quick jumps.
    public static func makeSearchNeedles(
        from rawText: String,
        fallback: String? = nil,
        columnBudgets: [Int] = [48, 26, 14]
    ) -> [String] {
        let cleanedText = StringSanitizers.stripTerminalControlSequences(rawText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\t", with: " ")

        let lines = cleanedText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let primaryLine = lines.first ?? (fallback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        guard !primaryLine.isEmpty else { return [] }

        let collapsedLine = primaryLine
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        var candidates: [String] = []
        func appendUnique(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !candidates.contains(trimmed) else { return }
            candidates.append(trimmed)
        }

        for columnBudget in columnBudgets {
            appendUnique(Self.prefixFittingColumns(primaryLine, maxColumns: columnBudget))
            if collapsedLine != primaryLine {
                appendUnique(Self.prefixFittingColumns(collapsedLine, maxColumns: columnBudget))
            }
        }
        return candidates
    }

    private static func prefixFittingColumns(_ text: String, maxColumns: Int) -> String {
        guard maxColumns > 0 else { return "" }
        var usedColumns = 0
        var endIndex = text.startIndex
        var truncated = false

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            let width = max(0, TerminalScreenTextHelper.graphemeDisplayWidth(ch))
            if usedColumns + width > maxColumns, endIndex > text.startIndex {
                truncated = true
                break
            }
            usedColumns += width
            idx = text.index(after: idx)
            endIndex = idx
        }

        var result = String(text[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        if truncated,
           endIndex < text.endIndex,
           let lastChar = result.last, lastChar.isASCII && (lastChar.isLetter || lastChar.isNumber),
           text[endIndex].isASCII && (text[endIndex].isLetter || text[endIndex].isNumber),
           let lastSpace = result.lastIndex(of: " ")
        {
            let trimmedWord = String(result[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines)
            if TerminalScreenTextHelper.displayColumnWidth(of: trimmedWord) >= max(8, maxColumns / 2) {
                result = trimmedWord
            }
        }
        return result
    }
}

public enum DetailsPanelTab: String, CaseIterable, Equatable, Sendable {
    case info
    case prompts
}

public struct SubagentNode: Identifiable, Equatable, Sendable {
    public let id: String
    public var parentID: String?
    public var name: String
    public var task: String?
    public var activity: String?
    public var state: SubagentState
    public var transcriptPath: String?
    public var startedAt: Date
    public var updatedAt: Date
    /// When it last finished. Kept once it is resumed, to tell records of the two runs apart.
    public var finishedAt: Date?

    public init(
        id: String,
        parentID: String? = nil,
        name: String,
        task: String? = nil,
        activity: String? = nil,
        state: SubagentState = .running,
        transcriptPath: String? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.task = task
        self.activity = activity
        self.state = state
        self.transcriptPath = transcriptPath
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
    }

    public var isActive: Bool { !state.isFinished }
    public var isFinished: Bool { state.isFinished }
    public var isWaitingInput: Bool { state == .waitingInput }
    public var isError: Bool { state.isError }
    public var hasUnseenError: Bool { state.hasUnseenError }
    public var needsAttention: Bool { state.needsAttention }

    /// Concise detail string shown alongside the subagent's name in the compact left rail.
    public var displayDetail: String? {
        if isWaitingInput, let activity, !activity.isEmpty {
            return activity
        }
        if let task, !task.isEmpty {
            return task
        }
        if let activity, !activity.isEmpty {
            return activity
        }
        return nil
    }
}

/// Flattened display item representing one node in a tab's `Main Agent -> Subagent` tree.
public struct SubagentTreeItem: Equatable, Sendable {
    public let node: SubagentNode
    public let depth: Int
    public let isLastSibling: Bool

    public init(node: SubagentNode, depth: Int, isLastSibling: Bool) {
        self.node = node
        self.depth = depth
        self.isLastSibling = isLastSibling
    }
}

public extension Array where Element == SubagentNode {
    /// Produces a stable depth-first flattened tree preserving chronological creation order
    /// within each parent level, safely deduplicating duplicate IDs and recovering multi-node
    /// parent cycles so no node is ever crashed on or silently dropped.
    func flattenedTreeItems(maxDepth: Int = 3) -> [SubagentTreeItem] {
        guard !isEmpty else { return [] }
        let safeMaxDepth = Swift.max(0, maxDepth)

        var uniqueByID: [String: SubagentNode] = [:]
        uniqueByID.reserveCapacity(count)
        for node in self {
            uniqueByID[node.id] = node
        }
        let validIDs = Set(uniqueByID.keys)
        let uniqueNodes = Array(uniqueByID.values)

        var childrenByParent: [String?: [SubagentNode]] = [:]
        for node in uniqueNodes {
            let effectiveParent: String?
            if let pid = node.parentID, pid != node.id, validIDs.contains(pid) {
                effectiveParent = pid
            } else {
                effectiveParent = nil
            }
            childrenByParent[effectiveParent, default: []].append(node)
        }

        let sortOrder: (SubagentNode, SubagentNode) -> Bool = { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id < rhs.id
        }

        var result: [SubagentTreeItem] = []
        result.reserveCapacity(uniqueNodes.count)
        var visited = Set<String>()
        var lastTopLevelResultIndex: Int?

        func walk(parentID: String?, depth: Int) {
            let siblings = (childrenByParent[parentID] ?? [])
                .filter { !visited.contains($0.id) }
                .sorted(by: sortOrder)
            for (index, child) in siblings.enumerated() {
                guard visited.insert(child.id).inserted else { continue }
                let clampedDepth = Swift.min(depth, safeMaxDepth)
                let isLast = (index == siblings.count - 1)
                if depth == 0 {
                    lastTopLevelResultIndex = result.count
                }
                result.append(SubagentTreeItem(node: child, depth: clampedDepth, isLastSibling: isLast))
                walk(parentID: child.id, depth: depth + 1)
            }
        }

        walk(parentID: nil, depth: 0)

        if visited.count < uniqueNodes.count {
            let remaining = uniqueNodes
                .filter { !visited.contains($0.id) }
                .sorted(by: sortOrder)

            var cycleRootIndices: [Int] = []
            for node in remaining {
                guard visited.insert(node.id).inserted else { continue }
                let itemIndex = result.count
                cycleRootIndices.append(itemIndex)
                result.append(SubagentTreeItem(node: node, depth: 0, isLastSibling: false))
                walk(parentID: node.id, depth: 1)
            }

            if !cycleRootIndices.isEmpty {
                if let prevLastTop = lastTopLevelResultIndex {
                    let prev = result[prevLastTop]
                    result[prevLastTop] = SubagentTreeItem(
                        node: prev.node,
                        depth: prev.depth,
                        isLastSibling: false
                    )
                }
                if let finalCycleRoot = cycleRootIndices.last {
                    let last = result[finalCycleRoot]
                    result[finalCycleRoot] = SubagentTreeItem(
                        node: last.node,
                        depth: last.depth,
                        isLastSibling: true
                    )
                }
            }
        }

        return result
    }
}

public struct TabLaunchProfile: Equatable, Sendable {
    public var agentKind: AgentKind
    public var command: String?
    public var workingDirectory: String?
    public var titleOverride: String?

    public init(
        agentKind: AgentKind = .shell,
        command: String? = nil,
        workingDirectory: String? = nil,
        titleOverride: String? = nil
    ) {
        self.agentKind = agentKind
        self.command = command
        self.workingDirectory = workingDirectory
        self.titleOverride = titleOverride
    }

    public static func shell(workingDirectory: String? = nil) -> TabLaunchProfile {
        TabLaunchProfile(agentKind: .shell, workingDirectory: workingDirectory)
    }

    public static func agent(_ kind: AgentKind, workingDirectory: String? = nil) -> TabLaunchProfile {
        TabLaunchProfile(agentKind: kind, command: kind.cliName, workingDirectory: workingDirectory)
    }
}

/// Cool-toned palette for lightweight colored-subheading tab groups.
/// Warm colors and green are reserved for agent status dots (yellow = running, green = done, red = waiting).
public enum TabGroupColor: String, CaseIterable, Equatable, Hashable, Sendable {
    case blue
    case violet
    case teal
    case pink
    case gray

    /// Colors eligible for automatic assignment when creating a group (`gray` is manual-only).
    public static let autoAssignable: [TabGroupColor] = [.blue, .violet, .teal, .pink]

    public var displayName: String {
        switch self {
        case .blue: "Blue"
        case .violet: "Violet"
        case .teal: "Teal"
        case .pink: "Pink"
        case .gray: "Gray"
        }
    }

    public func color(for theme: MewtyTheme) -> MewtyColor {
        switch self {
        case .blue:
            theme.isDark
                ? MewtyColor(r8: 0x82, g8: 0xB6, b8: 0xEC)
                : MewtyColor(r8: 0x2E, g8: 0x66, b8: 0x9C)
        case .violet:
            theme.isDark
                ? MewtyColor(r8: 0xB5, g8: 0xA5, b8: 0xE8)
                : MewtyColor(r8: 0x68, g8: 0x56, b8: 0x98)
        case .teal:
            theme.isDark
                ? MewtyColor(r8: 0x5D, g8: 0xC3, b8: 0xC9)
                : MewtyColor(r8: 0x00, g8: 0x74, b8: 0x7B)
        case .pink:
            theme.isDark
                ? MewtyColor(r8: 0xD5, g8: 0x9B, b8: 0xCB)
                : MewtyColor(r8: 0x85, g8: 0x4B, b8: 0x7E)
        case .gray:
            theme.secondary
        }
    }
}

/// In-memory colored-subheading tab group owned by `TabStore`.
public struct TabGroup: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var color: TabGroupColor
    public var isCollapsed: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        color: TabGroupColor,
        isCollapsed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.isCollapsed = isCollapsed
    }
}

/// Single definition of "this tab needs the user", shared by the Dock badge, the Inbox indicator,
/// `⌘⇧U`, and the command palette's `!` filter so they never disagree about which tabs count.
public enum TabAttention {
    /// The tab itself is blocked on input or has an unread notification, ignoring its subagents.
    public static func isNeededByTabItself(status: AgentStatus, hasUnreadNotification: Bool) -> Bool {
        status == .waitingInput || hasUnreadNotification
    }

    public static func isNeeded(
        status: AgentStatus,
        hasUnreadNotification: Bool,
        subagents: [SubagentNode]
    ) -> Bool {
        isNeededByTabItself(status: status, hasUnreadNotification: hasUnreadNotification)
            || subagents.contains(where: \.needsAttention)
    }
}

/// Immutable UI snapshot rendered by `TabRailView`, `DetailsPanelView`, and `QuickSwitcherPanel`.
public struct TabSnapshot: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let displayTitle: String
    public let customTitle: String?
    public let agentTitle: String?
    public let projectName: String
    public let workingDirectory: String
    public let gitBranch: String?
    public let agentKind: AgentKind
    public let status: AgentStatus
    public let ttyName: String?
    public let foregroundPID: pid_t?
    public let trackedAgentPID: pid_t?
    public let sessionID: String?
    public let transcriptPath: String?
    public let promptHistory: [PromptHistoryEntry]
    public let latestNotification: String?
    public let hasUnreadNotification: Bool
    public let hasCompletedTurn: Bool
    public let subagents: [SubagentNode]
    public let isSubagentTreeExpanded: Bool
    public let selectedSubagentID: String?
    public let group: TabGroup?
    public let isActive: Bool

    /// Whether this tab or any of its subagents is blocked waiting for user input or has an unseen failure.
    public var isWaitingForIntervention: Bool {
        status == .waitingInput || subagents.contains(where: \.needsAttention)
    }

    public var needsAttention: Bool {
        TabAttention.isNeeded(
            status: status,
            hasUnreadNotification: hasUnreadNotification,
            subagents: subagents
        )
    }

    /// Subagents listed under this tab. The Inbox narrows the tree to those still working or
    /// asking for attention, so whatever put the tab there is always visible beneath it.
    public func listedSubagents(inInbox: Bool) -> [SubagentNode] {
        inInbox ? subagents.filter { $0.isActive || $0.needsAttention } : subagents
    }

    /// Whether this tab or any of its subagents is actively running.
    public var isRunningOrActive: Bool {
        status == .running || subagents.contains(where: \.isActive)
    }

    /// Whether this tab is a completed coding agent session (has completed a turn or has prompt history,
    /// is not a plain idle shell, and is neither waiting for intervention nor actively running).
    public var isCompletedAgent: Bool {
        agentKind != .shell
            && status == .idle
            && (hasCompletedTurn || !promptHistory.isEmpty)
            && !isRunningOrActive
            && !isWaitingForIntervention
    }

    public init(
        id: UUID,
        displayTitle: String,
        customTitle: String? = nil,
        agentTitle: String? = nil,
        projectName: String? = nil,
        workingDirectory: String,
        gitBranch: String? = nil,
        agentKind: AgentKind,
        status: AgentStatus,
        ttyName: String? = nil,
        foregroundPID: pid_t? = nil,
        trackedAgentPID: pid_t? = nil,
        sessionID: String? = nil,
        transcriptPath: String? = nil,
        promptHistory: [PromptHistoryEntry] = [],
        latestNotification: String? = nil,
        hasUnreadNotification: Bool = false,
        hasCompletedTurn: Bool? = nil,
        subagents: [SubagentNode],
        isSubagentTreeExpanded: Bool,
        selectedSubagentID: String? = nil,
        group: TabGroup? = nil,
        isActive: Bool
    ) {
        self.id = id
        self.displayTitle = displayTitle
        self.customTitle = customTitle
        self.agentTitle = agentTitle
        self.projectName = projectName ?? displayTitle
        self.workingDirectory = workingDirectory
        self.gitBranch = gitBranch
        self.agentKind = agentKind
        self.status = status
        self.ttyName = ttyName
        self.foregroundPID = foregroundPID
        self.trackedAgentPID = trackedAgentPID
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.promptHistory = promptHistory
        self.latestNotification = latestNotification
        self.hasUnreadNotification = hasUnreadNotification
        self.hasCompletedTurn = hasCompletedTurn ?? (agentKind != .shell && status == .idle)
        self.subagents = subagents
        self.isSubagentTreeExpanded = isSubagentTreeExpanded
        self.selectedSubagentID = selectedSubagentID
        self.group = group
        self.isActive = isActive
    }
}

/// Abstraction over a tab session so `TabStore` can be unit-tested without spawning real PTYs.
@MainActor
public protocol TabSessionProviding: AnyObject, Identifiable where ID == UUID {
    var id: UUID { get }
    var workingDirectory: String { get }
    var resolvedWorkingDirectory: String { get }
    var projectName: String { get }
    var gitBranch: String? { get }
    var agentKind: AgentKind { get }
    var status: AgentStatus { get }
    var displayTitle: String { get }
    var customTitle: String? { get }
    var agentTitle: String? { get }
    var ttyName: String? { get }
    var foregroundPID: pid_t? { get }
    var trackedAgentPID: pid_t? { get }
    var sessionID: String? { get }
    var transcriptPath: String? { get }
    var promptHistory: [PromptHistoryEntry] { get }
    var latestNotification: String? { get }
    var hasUnreadNotification: Bool { get }
    var hasCompletedTurn: Bool { get }
    var isTabSelected: Bool { get set }
    var subagents: [SubagentNode] { get }
    var isSubagentTreeExpanded: Bool { get set }
    var hasExited: Bool { get }
    var onChange: ((any TabSessionProviding) -> Void)? { get set }
    var onExited: ((any TabSessionProviding) -> Void)? { get set }

    func markNotificationsRead()
    func markNotificationsRead(notify: Bool)
    func setCustomTitle(_ title: String?)
    func setSubagentTreeExpanded(_ expanded: Bool, notify: Bool)
    @discardableResult
    func jumpToPrompt(id: String) -> Bool
    @discardableResult
    func jumpToSubagent(id: String) -> Bool
    func currentProcessTree() -> [ProcessDescriptor]
    func terminate()
}

public extension TabSessionProviding {
    var customTitle: String? { nil }
    var agentTitle: String? { nil }
    var hasCompletedTurn: Bool { agentKind != .shell && status == .idle }

    func setCustomTitle(_: String?) {}

    func markNotificationsRead(notify _: Bool) {
        markNotificationsRead()
    }

    func setSubagentTreeExpanded(_ expanded: Bool, notify _: Bool) {
        isSubagentTreeExpanded = expanded
    }

    @discardableResult
    func jumpToSubagent(id _: String) -> Bool {
        false
    }
}
