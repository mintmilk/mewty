import Darwin
import Foundation

public enum AgentKind: String, CaseIterable, Equatable, Sendable {
    case shell
    case claude
    case pi
    case agy

    /// Canonical list of supported coding agents (excluding plain `.shell`).
    public static let codingAgents: [AgentKind] = [.claude, .pi, .agy]

    /// Returns `codingAgents` with `defaultFirst` moved to the front when it is a coding agent.
    public static func orderedCodingAgents(defaultFirst: AgentKind) -> [AgentKind] {
        guard codingAgents.contains(defaultFirst) else { return codingAgents }
        return [defaultFirst] + codingAgents.filter { $0 != defaultFirst }
    }

    public var cliName: String? {
        self == .shell ? nil : rawValue
    }

    public var displayName: String {
        rawValue
    }

    /// Canonical user-facing title shared across Settings, menus, notifications, and command palette.
    public var displayTitle: String {
        descriptor?.title ?? "Shell"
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

/// A historical user prompt recorded from an agent's JSONL transcript for the right Details Panel's
/// Prompts tab, enabling one-click quick jump inside the terminal scrollback.
public struct PromptHistoryEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public var text: String
    public var preview: String
    public var timestamp: Date
    public var anchorRow: UInt?
    public var agentKind: AgentKind

    public init(
        id: String = UUID().uuidString,
        text: String,
        preview: String? = nil,
        timestamp: Date = Date(),
        anchorRow: UInt? = nil,
        agentKind: AgentKind = .shell
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.text = cleaned
        self.preview = preview ?? Self.makePreview(from: cleaned)
        self.timestamp = timestamp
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

public struct BackgroundTaskInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public var summary: String?
    public var startedAt: Date

    public init(
        id: String,
        summary: String? = nil,
        startedAt: Date = Date()
    ) {
        self.id = id
        self.summary = summary
        self.startedAt = startedAt
    }
}

/// Active foreground OpenSSH connection metadata observed via Darwin `libproc`.
public struct SSHConnectionInfo: Equatable, Hashable, Sendable {
    public let host: String
    public let user: String?
    public let port: Int?

    public init(host: String, user: String? = nil, port: Int? = nil) {
        self.host = host
        self.user = user
        self.port = port
    }

    /// Human-readable target summary such as `deploy@prod-api:2222` or `prod-api`.
    public var displayTarget: String {
        var result = host
        if let user, !user.isEmpty {
            result = "\(user)@\(result)"
        }
        if let port {
            result = "\(result):\(port)"
        }
        return result
    }
}

public struct SubagentNode: Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var task: String?
    public var activity: String?
    public var state: SubagentState
    public var transcriptPath: String?
    public var startedAt: Date
    public var updatedAt: Date
    /// When it last finished. Kept once it is resumed, to tell records of the two runs apart.
    public var finishedAt: Date?
    /// `true` once a finished subagent's brief post-completion grace window in the left tab rail has
    /// expired. History remains available in Details -> Info, and unseen errors stay visible.
    public var hiddenInRail: Bool

    public init(
        id: String,
        name: String,
        task: String? = nil,
        activity: String? = nil,
        state: SubagentState = .running,
        transcriptPath: String? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date(),
        finishedAt: Date? = nil,
        hiddenInRail: Bool = false
    ) {
        self.id = id
        self.name = name
        self.task = task
        self.activity = activity
        self.state = state
        self.transcriptPath = transcriptPath
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
        self.hiddenInRail = hiddenInRail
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

public extension Array where Element == SubagentNode {
    /// In the order they were started.
    var inOrder: [SubagentNode] { sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) } }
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
            MewtyColor(r8: 0x82, g8: 0xB6, b8: 0xEC)
        case .violet:
            MewtyColor(r8: 0xB5, g8: 0xA5, b8: 0xE8)
        case .teal:
            MewtyColor(r8: 0x5D, g8: 0xC3, b8: 0xC9)
        case .pink:
            MewtyColor(r8: 0xD5, g8: 0x9B, b8: 0xCB)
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

/// Unified ~6 pt status dot semantics shared across TabRowView, SubagentRowView,
/// StageHeaderView, TabGroupHeaderView, Details Info, QuickSwitcherPanel, and accessibility.
public enum StatusDotTone: Equatable, Sendable {
    /// Yellow, gentle breathing — main agent or subagent actively working.
    case running
    /// Yellow, static — main agent idle while waiting on background script/timer output.
    case waitingBackground
    /// Red, static — waiting for user input or failed/errored.
    case attention
    /// Green, static — ONLY confirmed completed turn (never plain `.idle` alone).
    case completed
    /// Neutral dot, static — shell, fresh idle agent without completed turn, or cancelled.
    case neutral

    public var isBreathing: Bool {
        self == .running
    }

    public var accessibilityLabel: String {
        switch self {
        case .running: "running"
        case .waitingBackground: "waiting for background task"
        case .attention: "needs attention"
        case .completed: "completed"
        case .neutral: "idle"
        }
    }
}

/// Pure display-state resolver for the single ~6 pt status dot across all views.
public enum StatusDotPresentation {
    public static func forTab(
        status: AgentStatus,
        agentKind: AgentKind,
        hasCompletedTurn: Bool,
        hasRunningSubagent: Bool = false,
        hasActiveBackgroundTasks: Bool = false
    ) -> StatusDotTone {
        switch status {
        case .waitingInput:
            return .attention
        case .running:
            return .running
        case .idle:
            if agentKind != .shell {
                if hasRunningSubagent {
                    return .running
                }
                if hasActiveBackgroundTasks {
                    return .waitingBackground
                }
                if hasCompletedTurn {
                    return .completed
                }
            }
            return .neutral
        }
    }

    public static func forTab(_ snapshot: TabSnapshot) -> StatusDotTone {
        forTab(
            status: snapshot.status,
            agentKind: snapshot.agentKind,
            hasCompletedTurn: snapshot.hasCompletedTurn,
            hasRunningSubagent: snapshot.subagents.contains(where: { $0.state == .running }),
            hasActiveBackgroundTasks: !snapshot.activeBackgroundTasks.isEmpty
        )
    }

    public static func forInboxTab(_ snapshot: TabSnapshot) -> StatusDotTone {
        guard let attention = snapshot.attention else {
            return forTab(snapshot)
        }
        if attention.isIntervention {
            return .attention
        }
        if snapshot.agentKind != .shell && snapshot.hasCompletedTurn {
            return .completed
        }
        return .neutral
    }

    public static func forSubagent(_ state: SubagentState) -> StatusDotTone {
        switch state {
        case .running: .running
        case .waitingInput, .failed: .attention
        case .done: .completed
        }
    }
}

/// Structured attention state for one tab: exact reason, priority, jump target (`subagentID`),
/// and Inbox presentation text. Single source of truth shared by Inbox, Dock badge, `⌘⇧U`,
/// notification navigation, and Command Palette `!`.
public struct TabAttentionState: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case mainWaiting(message: String?)
        case subagentWaiting(subagentID: String, name: String, detail: String?)
        case subagentFailure(subagentID: String, name: String, detail: String?)
        case unreadCompletion(message: String?)
    }

    /// Lower raw value = higher priority:
    /// Main waiting > Subagent waiting/unseen failure > Unread completion/notification.
    public enum Priority: Int, Comparable, Equatable, Sendable {
        case mainWaiting = 0
        case subagentIntervention = 1
        case unread = 2

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let reason: Reason

    public init(reason: Reason) {
        self.reason = reason
    }

    public var priority: Priority {
        switch reason {
        case .mainWaiting:
            .mainWaiting
        case .subagentWaiting, .subagentFailure:
            .subagentIntervention
        case .unreadCompletion:
            .unread
        }
    }

    public var targetSubagentID: String? {
        switch reason {
        case let .subagentWaiting(subagentID, _, _),
             let .subagentFailure(subagentID, _, _):
            subagentID
        case .mainWaiting, .unreadCompletion:
            nil
        }
    }

    /// True when active user intervention or error review is required (red dot).
    public var isIntervention: Bool {
        priority != .unread
    }

    /// Specific human-readable Inbox subtitle describing why this tab needs attention.
    /// Never echoes parent "Task completed" when a subagent awaits approval or failed!
    public var inboxDetail: String {
        switch reason {
        case let .mainWaiting(message):
            if let message, !message.isEmpty { return message }
            return "Waiting for input"
        case let .subagentWaiting(_, name, detail):
            if let detail, !detail.isEmpty {
                return "\(name): \(detail)"
            }
            return "\(name) waiting for input"
        case let .subagentFailure(_, name, detail):
            if let detail, !detail.isEmpty {
                return "\(name): \(detail)"
            }
            return "\(name) failed"
        case let .unreadCompletion(message):
            if let message, !message.isEmpty { return message }
            return "Completed"
        }
    }
}

/// Single definition of "this tab needs the user", shared by the Dock badge, Inbox,
/// `⌘⇧U`, notification navigation, and the command palette's `!` filter.
public enum TabAttention {
    /// Evaluates the single highest-priority attention reason and jump target for a tab.
    public static func evaluate(
        status: AgentStatus,
        latestNotification: String?,
        hasUnreadNotification: Bool,
        subagents: [SubagentNode]
    ) -> TabAttentionState? {
        let trimmedNotification = latestNotification?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMessage = (trimmedNotification?.isEmpty == false) ? trimmedNotification : nil

        if status == .waitingInput {
            return TabAttentionState(reason: .mainWaiting(message: cleanMessage))
        }
        if let waitingSub = subagents.first(where: { $0.state == .waitingInput }) {
            return TabAttentionState(reason: .subagentWaiting(
                subagentID: waitingSub.id,
                name: waitingSub.name,
                detail: waitingSub.displayDetail
            ))
        }
        if let failedSub = subagents.first(where: { $0.hasUnseenError }) {
            return TabAttentionState(reason: .subagentFailure(
                subagentID: failedSub.id,
                name: failedSub.name,
                detail: failedSub.displayDetail
            ))
        }
        if hasUnreadNotification {
            return TabAttentionState(reason: .unreadCompletion(message: cleanMessage))
        }
        return nil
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
    public let sshConnection: SSHConnectionInfo?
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
    public let activeBackgroundTasks: [BackgroundTaskInfo]
    public let isSubagentTreeExpanded: Bool
    public let selectedSubagentID: String?
    public let group: TabGroup?
    public let isActive: Bool

    /// Unified attention state (reason, priority, target subagent ID, and Inbox detail).
    public var attention: TabAttentionState? {
        TabAttention.evaluate(
            status: status,
            latestNotification: latestNotification,
            hasUnreadNotification: hasUnreadNotification,
            subagents: subagents
        )
    }

    /// Whether this tab or any of its subagents is blocked waiting for user input or has an unseen failure.
    public var isWaitingForIntervention: Bool {
        attention?.isIntervention ?? false
    }

    public var needsAttention: Bool {
        attention != nil
    }

    /// Subagents listed under this tab. In Inbox mode, shows only subagents requiring intervention.
    /// In normal mode, shows active subagents, subagents needing attention, and recently finished
    /// subagents still within their brief rail retention window (`!hiddenInRail`).
    public func listedSubagents(inInbox: Bool) -> [SubagentNode] {
        if inInbox {
            return subagents.filter(\.needsAttention)
        }
        return subagents.filter { $0.isActive || $0.needsAttention || !$0.hiddenInRail }
    }

    /// Whether this tab is actively displaying a foreground SSH connection (plain shell running `ssh`).
    public var isSSHActive: Bool {
        agentKind == .shell && sshConnection != nil
    }

    /// Whether this tab, any of its subagents, or any background command/timer is actively running.
    public var isRunningOrActive: Bool {
        status == .running
            || subagents.contains(where: \.isActive)
            || !activeBackgroundTasks.isEmpty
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
        sshConnection: SSHConnectionInfo? = nil,
        status: AgentStatus,
        ttyName: String? = nil,
        foregroundPID: pid_t? = nil,
        trackedAgentPID: pid_t? = nil,
        sessionID: String? = nil,
        transcriptPath: String? = nil,
        promptHistory: [PromptHistoryEntry] = [],
        latestNotification: String? = nil,
        hasUnreadNotification: Bool = false,
        hasCompletedTurn: Bool = false,
        subagents: [SubagentNode],
        activeBackgroundTasks: [BackgroundTaskInfo] = [],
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
        self.sshConnection = sshConnection
        self.status = status
        self.ttyName = ttyName
        self.foregroundPID = foregroundPID
        self.trackedAgentPID = trackedAgentPID
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.promptHistory = promptHistory
        self.latestNotification = latestNotification
        self.hasUnreadNotification = hasUnreadNotification
        self.hasCompletedTurn = hasCompletedTurn
        self.subagents = subagents
        self.activeBackgroundTasks = activeBackgroundTasks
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
    var sshConnection: SSHConnectionInfo? { get }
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
    /// Whether the latest turn finished successfully.
    var hasCompletedTurn: Bool { get }
    var isTabSelected: Bool { get set }
    var subagents: [SubagentNode] { get }
    var activeBackgroundTasks: [BackgroundTaskInfo] { get }
    var isSubagentTreeExpanded: Bool { get set }
    var hasExited: Bool { get }
    var onChange: ((any TabSessionProviding) -> Void)? { get set }
    var onExited: ((any TabSessionProviding) -> Void)? { get set }

    @discardableResult
    func markNotificationsRead(notify: Bool) -> Bool
    func setCustomTitle(_ title: String?)
    func setSubagentTreeExpanded(_ expanded: Bool, notify: Bool)
    @discardableResult
    func jumpToPrompt(id: String) -> Bool
    @discardableResult
    func jumpToSubagent(id: String) -> Bool
    func terminate()
}

public extension TabSessionProviding {
    var sshConnection: SSHConnectionInfo? { nil }
    var activeBackgroundTasks: [BackgroundTaskInfo] { [] }

    func markNotificationsRead() {
        markNotificationsRead(notify: true)
    }

    func setSubagentTreeExpanded(_ expanded: Bool, notify _: Bool) {
        isSubagentTreeExpanded = expanded
    }

    @discardableResult
    func jumpToSubagent(id _: String) -> Bool {
        false
    }
}
