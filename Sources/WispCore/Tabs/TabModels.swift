import Darwin
import Foundation

public enum AgentKind: String, CaseIterable, Equatable, Sendable {
    case shell
    case claude
    case codex
    case pi
    case agy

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

/// Three-state indicator matching Otty minimal aesthetics:
/// idle (dim), running (active green), waitingInput (warm amber).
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
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    /// Clean single-line needle suited for Ghostty's native `search:` binding action.
    public var searchNeedle: String {
        let firstLine = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? preview
        return String(firstLine.prefix(72))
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
    /// within each parent level and guarding against cycles or dangling parent references.
    func flattenedTreeItems(maxDepth: Int = 3) -> [SubagentTreeItem] {
        guard !isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: map { ($0.id, $0) })
        var childrenByParent: [String?: [SubagentNode]] = [:]

        for node in self {
            let effectiveParent: String?
            if let pid = node.parentID, pid != node.id, byID[pid] != nil {
                effectiveParent = pid
            } else {
                effectiveParent = nil
            }
            childrenByParent[effectiveParent, default: []].append(node)
        }

        var result: [SubagentTreeItem] = []
        var visited = Set<String>()

        func walk(parentID: String?, depth: Int) {
            let siblings = (childrenByParent[parentID] ?? []).sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
                return lhs.id < rhs.id
            }
            for (index, child) in siblings.enumerated() {
                guard visited.insert(child.id).inserted else { continue }
                let clampedDepth = Swift.min(depth, maxDepth)
                let isLast = (index == siblings.count - 1)
                result.append(SubagentTreeItem(node: child, depth: clampedDepth, isLastSibling: isLast))
                walk(parentID: child.id, depth: depth + 1)
            }
        }

        walk(parentID: nil, depth: 0)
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

/// Immutable UI snapshot rendered by `TabRailView`, `DetailsPanelView`, and `QuickSwitcherPanel`.
public struct TabSnapshot: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let displayTitle: String
    public let projectName: String
    public let workingDirectory: String
    public let gitBranch: String?
    public let agentKind: AgentKind
    public let status: AgentStatus
    public let ttyName: String?
    public let foregroundPid: pid_t?
    public let trackedAgentPID: pid_t?
    public let sessionID: String?
    public let transcriptPath: String?
    public let promptHistory: [PromptHistoryEntry]
    public let latestNotification: String?
    public let hasUnreadNotification: Bool
    public let subagents: [SubagentNode]
    public let isSubagentTreeExpanded: Bool
    public let isActive: Bool

    public init(
        id: UUID,
        displayTitle: String,
        projectName: String? = nil,
        workingDirectory: String,
        gitBranch: String? = nil,
        agentKind: AgentKind,
        status: AgentStatus,
        ttyName: String? = nil,
        foregroundPid: pid_t? = nil,
        trackedAgentPID: pid_t? = nil,
        sessionID: String? = nil,
        transcriptPath: String? = nil,
        promptHistory: [PromptHistoryEntry] = [],
        latestNotification: String? = nil,
        hasUnreadNotification: Bool = false,
        subagents: [SubagentNode],
        isSubagentTreeExpanded: Bool,
        isActive: Bool
    ) {
        self.id = id
        self.displayTitle = displayTitle
        self.projectName = projectName ?? displayTitle
        self.workingDirectory = workingDirectory
        self.gitBranch = gitBranch
        self.agentKind = agentKind
        self.status = status
        self.ttyName = ttyName
        self.foregroundPid = foregroundPid
        self.trackedAgentPID = trackedAgentPID
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.promptHistory = promptHistory
        self.latestNotification = latestNotification
        self.hasUnreadNotification = hasUnreadNotification
        self.subagents = subagents
        self.isSubagentTreeExpanded = isSubagentTreeExpanded
        self.isActive = isActive
    }
}
