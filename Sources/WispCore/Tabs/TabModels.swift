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

public struct SubagentNode: Identifiable, Equatable, Sendable {
    public let id: String
    public var parentID: String?
    public var name: String
    public var task: String?
    public var status: AgentStatus
    public var transcriptPath: String?
    public var startedAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        parentID: String? = nil,
        name: String,
        task: String? = nil,
        status: AgentStatus = .running,
        transcriptPath: String? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.task = task
        self.status = status
        self.transcriptPath = transcriptPath
        self.startedAt = startedAt
        self.updatedAt = updatedAt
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

/// Immutable UI snapshot rendered by `TabRailView` and `QuickSwitcherPanel`.
public struct TabSnapshot: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let displayTitle: String
    public let workingDirectory: String
    public let agentKind: AgentKind
    public let status: AgentStatus
    public let subagents: [SubagentNode]
    public let isSubagentTreeExpanded: Bool
    public let isActive: Bool

    public init(
        id: UUID,
        displayTitle: String,
        workingDirectory: String,
        agentKind: AgentKind,
        status: AgentStatus,
        subagents: [SubagentNode],
        isSubagentTreeExpanded: Bool,
        isActive: Bool
    ) {
        self.id = id
        self.displayTitle = displayTitle
        self.workingDirectory = workingDirectory
        self.agentKind = agentKind
        self.status = status
        self.subagents = subagents
        self.isSubagentTreeExpanded = isSubagentTreeExpanded
        self.isActive = isActive
    }
}
