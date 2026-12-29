import Darwin
import Foundation

public enum HookEventKind: String, Codable, Equatable, Sendable {
    case running
    case waitingInput = "waiting_input"
    case idle
    case subagentStart = "subagent_start"
    case subagentStop = "subagent_stop"
    case sessionEnd = "session_end"
}

public enum SubagentState: String, Codable, Equatable, Sendable {
    case running
    case waitingInput = "waiting_input"
    case done
    case error

    public var agentStatus: AgentStatus {
        switch self {
        case .running: .running
        case .waitingInput: .waitingInput
        case .done, .error: .idle
        }
    }
}

public struct HookSubagentPayload: Codable, Equatable, Sendable {
    public let id: String
    public let parentID: String?
    public let name: String?
    public let task: String?
    public let state: SubagentState?
    public let transcriptPath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case parentID = "parent_id"
        case name
        case task
        case state
        case transcriptPath = "transcript_path"
    }

    public init(
        id: String,
        parentID: String? = nil,
        name: String? = nil,
        task: String? = nil,
        state: SubagentState? = nil,
        transcriptPath: String? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.task = task
        self.state = state
        self.transcriptPath = transcriptPath
    }
}

/// Unified, tolerant Hook event decoded from either Mewty's native v1 NDJSON schema
/// or raw Agent hook payloads (Claude Code `hook_event_name`, Codex `agent-turn-complete`).
public struct HookEvent: Equatable, Sendable {
    public let version: Int
    public let tabID: UUID?
    public let agent: AgentKind?
    public let event: HookEventKind
    public let sessionID: String?
    public let transcriptPath: String?
    public let cwd: String?
    public let pid: pid_t?
    public let ancestorPIDs: [pid_t]
    public let prompt: String?
    public let notificationTitle: String?
    public let notificationMessage: String?
    public let subagent: HookSubagentPayload?

    public init(
        version: Int = 1,
        tabID: UUID? = nil,
        agent: AgentKind? = nil,
        event: HookEventKind,
        sessionID: String? = nil,
        transcriptPath: String? = nil,
        cwd: String? = nil,
        pid: pid_t? = nil,
        ancestorPIDs: [pid_t] = [],
        prompt: String? = nil,
        notificationTitle: String? = nil,
        notificationMessage: String? = nil,
        subagent: HookSubagentPayload? = nil
    ) {
        self.version = version
        self.tabID = tabID
        self.agent = agent
        self.event = event
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.cwd = cwd
        self.pid = pid
        self.ancestorPIDs = ancestorPIDs
        self.prompt = prompt
        self.notificationTitle = notificationTitle
        self.notificationMessage = notificationMessage
        self.subagent = subagent
    }

    /// Decodes a single NDJSON line or standalone JSON object into a normalized `HookEvent`.
    /// Returns `nil` for malformed or unrecognizable payloads instead of throwing.
    public static func decode(from data: Data) -> HookEvent? {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return decode(dictionary: rawObject)
    }

    public static func decode(from jsonLine: String) -> HookEvent? {
        let trimmed = jsonLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return decode(from: data)
    }

    public static func decode(dictionary dict: [String: Any]) -> HookEvent? {
        let version = intValue(dict["v"]) ?? 1
        let tabID = stringValue(dict["tab_id"]).flatMap { UUID(uuidString: $0) }
        let sessionID = stringValue(dict["session_id"])
            ?? stringValue(dict["conversationId"])
            ?? stringValue(dict["thread-id"])
            ?? stringValue(dict["thread_id"])
        let transcriptPath = stringValue(dict["transcript_path"])
            ?? stringValue(dict["transcriptPath"])
        let cwd = stringValue(dict["cwd"])
            ?? (dict["workspacePaths"] as? [String])?.first.flatMap { stringValue($0) }
        let pid = intValue(dict["pid"]).flatMap { $0 > 0 ? pid_t(exactly: $0) : nil }
        let ancestorPIDs: [pid_t] = (dict["ancestor_pids"] as? [Any])?.compactMap { raw in
            intValue(raw).flatMap { $0 > 1 ? pid_t(exactly: $0) : nil }
        } ?? []
        let prompt = stringValue(dict["prompt"])
            ?? stringValue(dict["lastUserInput"])
        let notificationTitle = stringValue(dict["title"])
        let notificationMessage = stringValue(dict["message"])

        var agent = stringValue(dict["agent"]).flatMap(AgentClassifier.parseAgentAlias)

        // Resolve event kind with priority:
        // 1. Explicit Mewty `event` field
        // 2. Claude Code `hook_event_name`
        // 3. Antigravity (`agy`) camelCase `hookEventName`
        // 4. Codex CLI `type` (e.g. `agent-turn-complete`)
        let resolvedEvent: HookEventKind?
        if let rawEvent = stringValue(dict["event"]), let mapped = mapMewtyEvent(rawEvent) {
            resolvedEvent = mapped
        } else if let claudeEvent = stringValue(dict["hook_event_name"]) {
            let notificationType = stringValue(dict["notification_type"])
            resolvedEvent = mapClaudeHookEvent(
                claudeEvent,
                notificationType: notificationType,
                notificationTitle: notificationTitle,
                notificationMessage: notificationMessage
            )
            if agent == nil {
                agent = .claude
            }
        } else if let agyEvent = stringValue(dict["hookEventName"]) {
            resolvedEvent = mapAgyHookEvent(agyEvent)
            if agent == nil {
                agent = .agy
            }
        } else if let codexType = stringValue(dict["type"]), let mapped = mapCodexEvent(codexType) {
            resolvedEvent = mapped
            if agent == nil {
                agent = .codex
            }
        } else {
            resolvedEvent = nil
        }

        guard let event = resolvedEvent else {
            return nil
        }

        let subagent = decodeSubagent(from: dict, event: event)

        return HookEvent(
            version: version,
            tabID: tabID,
            agent: agent,
            event: event,
            sessionID: sessionID,
            transcriptPath: transcriptPath,
            cwd: cwd,
            pid: pid,
            ancestorPIDs: ancestorPIDs,
            prompt: prompt,
            notificationTitle: notificationTitle,
            notificationMessage: notificationMessage,
            subagent: subagent
        )
    }

    // MARK: - Mapping Helpers

    private static func mapMewtyEvent(_ raw: String) -> HookEventKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "working", "busy", "active", "tool_use", "pre_tool_use", "user_prompt_submit":
            return .running
        case "waiting_input", "waiting", "permission", "permission_request", "needs_input", "elicitation":
            return .waitingInput
        case "idle", "stop", "stopped", "done", "ready", "turn_complete":
            return .idle
        case "subagent_start":
            return .subagentStart
        case "subagent_stop":
            return .subagentStop
        case "session_end":
            return .sessionEnd
        default:
            return nil
        }
    }

    private static func mapClaudeHookEvent(
        _ raw: String,
        notificationType: String?,
        notificationTitle: String?,
        notificationMessage: String?
    ) -> HookEventKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "SessionStart":
            return .idle
        case "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure":
            return .running
        case "PermissionRequest", "Elicitation":
            return .waitingInput
        case "Notification":
            if let type = notificationType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !type.isEmpty
            {
                switch type {
                case "idle_prompt":
                    return .idle
                case "permission_prompt", "elicitation_dialog", "elicitation", "auth_error":
                    return .waitingInput
                case "auth_success":
                    // Informational auth confirmation; never misclassify as waiting for input.
                    return nil
                default:
                    break
                }
            }
            if notificationTitle != nil || notificationMessage != nil {
                let status = AgentStatusTelemetry.classifyNotification(
                    title: notificationTitle ?? "",
                    body: notificationMessage ?? ""
                )
                return status == .idle ? .idle : .waitingInput
            }
            return .waitingInput
        case "Stop":
            return .idle
        case "SessionEnd":
            return .sessionEnd
        case "SubagentStart":
            return .subagentStart
        case "SubagentStop":
            return .subagentStop
        default:
            return mapMewtyEvent(raw)
        }
    }

    private static func mapCodexEvent(_ raw: String) -> HookEventKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "agent-turn-complete", "agent_turn_complete":
            return .idle
        case "agent-turn-start", "agent_turn_start":
            return .running
        default:
            return nil
        }
    }

    private static func mapAgyHookEvent(_ raw: String) -> HookEventKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "SessionStart":
            return .idle
        case "PreInvocation", "PostInvocation", "PreToolUse", "PostToolUse":
            return .running
        case "Stop":
            return .idle
        default:
            return mapMewtyEvent(raw)
        }
    }

    private static func decodeSubagent(from dict: [String: Any], event: HookEventKind) -> HookSubagentPayload? {
        if let subDict = dict["subagent"] as? [String: Any],
           let id = stringValue(subDict["id"]) {
            let state = stringValue(subDict["state"]).flatMap { SubagentState(rawValue: $0.lowercased()) }
            return HookSubagentPayload(
                id: id,
                parentID: stringValue(subDict["parent_id"]),
                name: stringValue(subDict["name"]),
                task: stringValue(subDict["task"]),
                state: state,
                transcriptPath: stringValue(subDict["transcript_path"])
            )
        }

        // Synthesize from Claude Code's flat `SubagentStart` / `SubagentStop` hook fields.
        if event == .subagentStart || event == .subagentStop,
           let id = stringValue(dict["agent_id"]) {
            let defaultState: SubagentState = event == .subagentStart ? .running : .done
            return HookSubagentPayload(
                id: id,
                parentID: stringValue(dict["parent_agent_id"]),
                name: stringValue(dict["agent_type"]) ?? stringValue(dict["agent_name"]),
                task: stringValue(dict["task"]) ?? stringValue(dict["description"]),
                state: defaultState,
                transcriptPath: stringValue(dict["agent_transcript_path"])
            )
        }

        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            // Guard against CFBoolean bridged as NSNumber so JSON true/false never decode as 1/0.
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return nil
            }
            return num.intValue
        }
        if let num = raw as? Int { return num }
        if let str = raw as? String {
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}
