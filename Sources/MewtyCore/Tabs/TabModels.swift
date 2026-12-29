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
    case hook
    case transcript
    case terminalInput
}

/// A historical user prompt (or shell command) recorded for the right Details Panel's
/// Prompts / Outline tab, enabling one-click quick jump inside the terminal scrollback.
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
        source: PromptSource,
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

        // Start with the longest prefix that comfortably fits on one terminal row (~48 cols =
        // ~24 CJK chars or ~48 ASCII chars), then fall back to narrower widths for boxed/narrow TUIs.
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
            let width = max(0, ShellScreenLineExtractor.displayColumnWidth(of: String(ch)))
            if usedColumns + width > maxColumns, endIndex > text.startIndex {
                truncated = true
                break
            }
            usedColumns += width
            idx = text.index(after: idx)
            endIndex = idx
        }

        var result = String(text[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Avoid cutting an ASCII word in half when truncating (keeps match clean and natural).
        if truncated,
           endIndex < text.endIndex,
           let lastChar = result.last, lastChar.isASCII && (lastChar.isLetter || lastChar.isNumber),
           text[endIndex].isASCII && (text[endIndex].isLetter || text[endIndex].isNumber),
           let lastSpace = result.lastIndex(of: " ")
        {
            let trimmedWord = String(result[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines)
            if ShellScreenLineExtractor.displayColumnWidth(of: trimmedWord) >= max(8, maxColumns / 2) {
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
    public var status: AgentStatus
    public var isFinished: Bool
    public var isError: Bool
    public var transcriptPath: String?
    public var startedAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        parentID: String? = nil,
        name: String,
        task: String? = nil,
        activity: String? = nil,
        status: AgentStatus = .running,
        isFinished: Bool? = nil,
        isError: Bool = false,
        transcriptPath: String? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.task = task
        self.activity = activity
        self.status = status
        self.isFinished = isFinished ?? (status == .idle)
        self.isError = isError
        self.transcriptPath = transcriptPath
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    public var isActive: Bool {
        !isFinished && (status == .running || status == .waitingInput)
    }

    public var isWaitingInput: Bool {
        !isFinished && status == .waitingInput
    }

    /// Concise detail string shown alongside the subagent's name in the compact left rail.
    public var displayDetail: String? {
        if status == .waitingInput, let activity, !activity.isEmpty {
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

        // Deduplicate by ID without crashing (later entry wins if duplicate IDs appear).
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

        // Recover any remaining unvisited nodes (e.g. multi-node parent cycles A <-> B)
        // by breaking each cycle component at its chronologically earliest node at depth 0.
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

/// Adobe Illustrator-inspired vector layer color palette for tab tags and tab groups.
/// Each color renders as a crisp vertical stripe at the leading edge of a tab or group layer.
public enum TabTagColor: String, CaseIterable, Codable, Hashable, Sendable {
    case lightBlue
    case red
    case green
    case orange
    case violet
    case cyan
    case magenta
    case gold
    case gray

    /// Sequential layer color assignment order mirroring Adobe Illustrator's default new-layer cycle.
    public static let defaultCycle: [TabTagColor] = [
        .lightBlue,
        .red,
        .green,
        .orange,
        .violet,
        .cyan,
        .magenta,
        .gold,
        .gray,
    ]

    public var displayName: String {
        switch self {
        case .lightBlue: "Blue"
        case .red: "Red"
        case .green: "Green"
        case .orange: "Orange"
        case .violet: "Violet"
        case .cyan: "Cyan"
        case .magenta: "Magenta"
        case .gold: "Gold"
        case .gray: "Gray"
        }
    }

    /// Canonical vibrant sRGB color value.
    public var mewtyColor: MewtyColor {
        color(isDark: true)
    }

    /// Theme-adapted sRGB color tuned for crisp vertical bar legibility on both dark and light chrome.
    public func color(isDark: Bool) -> MewtyColor {
        switch self {
        case .lightBlue:
            isDark ? MewtyColor(r8: 0x4F, g8: 0x9E, b8: 0xFF) : MewtyColor(r8: 0x25, g8: 0x7A, b8: 0xEE)
        case .red:
            isDark ? MewtyColor(r8: 0xFF, g8: 0x5A, b8: 0x5F) : MewtyColor(r8: 0xE0, g8: 0x3E, b8: 0x45)
        case .green:
            isDark ? MewtyColor(r8: 0x34, g8: 0xC7, b8: 0x59) : MewtyColor(r8: 0x1E, g8: 0x9E, b8: 0x43)
        case .orange:
            isDark ? MewtyColor(r8: 0xFF, g8: 0x9F, b8: 0x0A) : MewtyColor(r8: 0xDF, g8: 0x79, b8: 0x00)
        case .violet:
            isDark ? MewtyColor(r8: 0xA8, g8: 0x55, b8: 0xF7) : MewtyColor(r8: 0x8B, g8: 0x3A, b8: 0xE2)
        case .cyan:
            isDark ? MewtyColor(r8: 0x22, g8: 0xD3, b8: 0xEE) : MewtyColor(r8: 0x08, g8: 0x98, b8: 0xB8)
        case .magenta:
            isDark ? MewtyColor(r8: 0xEC, g8: 0x48, b8: 0x99) : MewtyColor(r8: 0xD6, g8: 0x2F, b8: 0x80)
        case .gold:
            isDark ? MewtyColor(r8: 0xF5, g8: 0xC5, b8: 0x42) : MewtyColor(r8: 0xC8, g8: 0x96, b8: 0x0C)
        case .gray:
            isDark ? MewtyColor(r8: 0x98, g8: 0x98, b8: 0x9F) : MewtyColor(r8: 0x74, g8: 0x74, b8: 0x7C)
        }
    }
}

/// Visual color tag rendered as a vertical bar at the leading edge of a tab.
public struct TabTag: Hashable, Codable, Sendable {
    public var color: TabTagColor
    public var label: String?

    public init(color: TabTagColor, label: String? = nil) {
        self.color = color
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.label = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    public var displayName: String {
        label ?? color.displayName
    }
}

/// Collapsible vector-layer-style tab group modeled after Adobe Illustrator's Layers panel.
public struct TabGroup: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var color: TabTagColor
    public var isCollapsed: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        color: TabTagColor = .lightBlue,
        isCollapsed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.isCollapsed = isCollapsed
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
    public let subagents: [SubagentNode]
    public let isSubagentTreeExpanded: Bool
    public let selectedSubagentID: String?
    public let tag: TabTag?
    public let groupID: UUID?
    public let groupName: String?
    public let groupColor: TabTagColor?
    public let isActive: Bool

    /// Backwards-compatible alias for `foregroundPID`.
    public var foregroundPid: pid_t? { foregroundPID }

    /// Leading color used for flat views (e.g. Inbox) where group headers are hidden:
    /// explicit tab tag takes precedence, falling back to the containing layer group's color.
    public var effectiveLeadingColor: TabTagColor? {
        tag?.color ?? groupColor
    }

    /// Whether this tab or any of its subagents is currently blocked waiting for user input.
    public var isWaitingForIntervention: Bool {
        status == .waitingInput || subagents.contains(where: \.isWaitingInput)
    }

    /// Whether this tab currently requires user attention (waiting input, unread alert, or waiting subagent).
    public var needsAttention: Bool {
        isWaitingForIntervention || hasUnreadNotification
    }

    /// Whether this tab or any of its subagents is actively running.
    public var isRunningOrActive: Bool {
        status == .running || subagents.contains(where: \.isActive)
    }

    /// Whether this tab is a completed / ready coding agent (not a plain idle shell,
    /// and neither waiting for intervention nor actively running).
    public var isCompletedAgent: Bool {
        agentKind != .shell && status == .idle && !isRunningOrActive && !isWaitingForIntervention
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
        subagents: [SubagentNode],
        isSubagentTreeExpanded: Bool,
        selectedSubagentID: String? = nil,
        tag: TabTag? = nil,
        groupID: UUID? = nil,
        groupName: String? = nil,
        groupColor: TabTagColor? = nil,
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
        self.subagents = subagents
        self.isSubagentTreeExpanded = isSubagentTreeExpanded
        self.selectedSubagentID = selectedSubagentID
        self.tag = tag
        self.groupID = groupID
        self.groupName = groupName
        self.groupColor = groupColor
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
    var isResumingSession: Bool { get }
    var promptHistory: [PromptHistoryEntry] { get }
    var latestNotification: String? { get }
    var hasUnreadNotification: Bool { get }
    var isTabSelected: Bool { get set }
    var subagents: [SubagentNode] { get }
    var isSubagentTreeExpanded: Bool { get set }
    var hasExited: Bool { get }
    var onChange: ((any TabSessionProviding) -> Void)? { get set }
    var onExited: ((any TabSessionProviding) -> Void)? { get set }

    func applyHookEvent(_ event: HookEvent)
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
    /// One-way backwards-compatible alias for `foregroundPID` (eliminates mutual recursion).
    var foregroundPid: pid_t? { foregroundPID }
    var isResumingSession: Bool { false }
    var customTitle: String? { nil }
    var agentTitle: String? { nil }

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
