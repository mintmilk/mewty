import Foundation

/// Log adapter for Pi (`pi-coding-agent`) session transcripts:
/// `~/.pi/agent/sessions/--<encoded-cwd>--/*.jsonl`
///
/// Tracks:
/// - `message` assistant `toolCall` / `tool_use` blocks invoking subagent extensions
///   (`subagent`, `task`, `agent`, `spawn_agent`, `delegate`, `dispatch_agent`).
/// - Matching `toolResult` messages to mark subagents finished (including `isError`).
/// - `stopReason` (`toolUse` -> `.running`, `stop` / `end_turn` -> `.idle`).
/// - Custom extension subagent lifecycle entries (`subagent_start` / `subagent_update` / `subagent_stop`)
///   with unified state parsing so terminal states never regress to `.running`.
public struct PiLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .pi

    fileprivate static let subagentToolNames: Set<String> = [
        "subagent", "task", "agent", "spawn_agent", "delegate", "dispatch_agent",
    ]

    public init() {}

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        PiSessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        guard line.contains("\"message\""),
              let obj = AdapterJSON.parseObject(line),
              AdapterJSON.string(obj["type"]) == "message",
              let message = obj["message"] as? [String: Any],
              let role = AdapterJSON.string(message["role"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"])
            ?? AdapterJSON.parseTimestamp(message["timestamp"])
            ?? Date()

        switch role {
        case "assistant":
            let blocks = message["content"] as? [[String: Any]] ?? []
            var latestToolName: String?
            for block in blocks {
                let bType = AdapterJSON.string(block["type"])
                guard bType == "toolCall" || bType == "tool_use" else { continue }
                if let name = AdapterJSON.string(block["name"]) {
                    latestToolName = name
                }
            }

            if let latestToolName {
                return [.subagentUpsert(.activity(
                    id: subagentID,
                    activity: latestToolName,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

            let stopReason = AdapterJSON.firstString(in: message, keys: ["stopReason", "stop_reason"])
            if stopReason == "toolUse" || stopReason == "tool_use" {
                return [.subagentUpsert(.activity(
                    id: subagentID,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }
            if let stopReason, Self.terminalStopReasons.contains(stopReason) {
                return [.subagentUpsert(.finished(
                    id: subagentID,
                    isError: stopReason == "error" || stopReason == "aborted",
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

        case "toolResult":
            return [.subagentUpsert(.activity(
                id: subagentID,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]

        default:
            break
        }

        return []
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        PromptTranscriptReader.discoverLatestTranscript(
            agentKind: .pi,
            workingDirectory: context.workingDirectory,
            sessionID: context.sessionID,
            homeDirectory: context.homeDirectory,
            ignoreMaxAge: context.isResuming || (context.sessionID?.isEmpty == false),
            excludedTranscriptPaths: context.excludedTranscriptPaths,
            minimumModificationDate: context.minimumModificationDate,
            minimumCreationDate: context.minimumCreationDate
        )
    }

    // MARK: - Unified State Parsing

    fileprivate static let terminalStopReasons: Set<String> = [
        "stop", "end_turn", "length", "error", "aborted",
    ]

    fileprivate struct ParsedSubagentState {
        let status: AgentStatus
        let isFinished: Bool
        let isError: Bool
    }

    /// Parses an explicit subagent `state` field, returning `nil` when omitted or empty so
    /// activity-only `subagent_update` records never regress `.waitingInput` or `.finished`
    /// subagents back to `.running`.
    fileprivate static func parseSubagentState(_ raw: String?) -> ParsedSubagentState? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else {
            return nil
        }
        switch normalized {
        case "done", "completed", "finished", "stopped", "idle":
            return ParsedSubagentState(status: .idle, isFinished: true, isError: false)
        case "error", "failed", "aborted", "cancelled", "canceled":
            return ParsedSubagentState(status: .idle, isFinished: true, isError: true)
        case "waiting_input", "waiting", "blocked", "needs_input":
            return ParsedSubagentState(status: .waitingInput, isFinished: false, isError: false)
        default:
            return ParsedSubagentState(status: .running, isFinished: false, isError: false)
        }
    }
}

// MARK: - Stateful Per-Session Parser

private final class PiSessionParser: AgentSessionParser, @unchecked Sendable {
    private struct TrackedCall {
        let id: String
        let name: String
        let task: String?
    }

    let agentKind: AgentKind = .pi
    let mainTranscriptPath: String

    private var trackedCalls: [String: TrackedCall] = [:]
    private var sequence: Int = 0

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String, extractPrompts: Bool) -> [LogStreamEvent] {
        if !line.contains("\"message\"")
            && !line.contains("subagent")
            && !line.contains("\"session_info\"")
        {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        switch type {
        case "message":
            guard let message = obj["message"] as? [String: Any],
                  let role = AdapterJSON.string(message["role"])
            else { return [] }

            let resolvedTimestamp = AdapterJSON.parseTimestamp(obj["timestamp"])
                ?? AdapterJSON.parseTimestamp(message["timestamp"])
                ?? timestamp

            switch role {
            case "user":
                if extractPrompts,
                   let prompt = PromptTranscriptReader.extractPrompt(fromObject: obj, agentKind: .pi)
                {
                    events.append(.userPrompt(prompt))
                }

            case "assistant":
                let blocks = message["content"] as? [[String: Any]] ?? []
                var sawToolCall = false
                for block in blocks {
                    let bType = AdapterJSON.string(block["type"])
                    guard bType == "toolCall" || bType == "tool_use" else { continue }
                    sawToolCall = true

                    let rawName = AdapterJSON.string(block["name"]) ?? ""
                    guard PiLogAdapter.subagentToolNames.contains(rawName.lowercased()) else { continue }
                    let callID = AdapterJSON.string(block["id"]) ?? nextSequenceID(prefix: "pi-sub")
                    let args = (block["arguments"] as? [String: Any])
                        ?? (block["input"] as? [String: Any])
                        ?? (AdapterJSON.parseEmbeddedJSON(block["arguments"]) as? [String: Any])
                        ?? [:]

                    let subName = AdapterJSON.firstString(
                        in: args,
                        keys: ["agent", "role", "subagent_type", "name"]
                    ) ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.firstString(in: args, keys: ["task", "description", "prompt"])
                    )
                    trackedCalls[callID] = TrackedCall(id: callID, name: subName, task: task)
                    events.append(.subagentUpsert(.started(
                        id: callID,
                        name: subName,
                        task: task,
                        timestamp: resolvedTimestamp
                    )))
                }

                let stopReason = AdapterJSON.firstString(in: message, keys: ["stopReason", "stop_reason"])
                if sawToolCall || stopReason == "toolUse" || stopReason == "tool_use" {
                    events.append(.sessionStatus(.running))
                } else if let stopReason, PiLogAdapter.terminalStopReasons.contains(stopReason) {
                    events.append(.sessionStatus(.idle))
                }

            case "toolResult":
                let callID = AdapterJSON.firstString(in: message, keys: ["toolCallId", "tool_use_id"])
                    ?? AdapterJSON.string(obj["toolCallId"])
                if let callID, let tracked = trackedCalls.removeValue(forKey: callID) {
                    let isError = AdapterJSON.bool(message["isError"])
                        ?? AdapterJSON.bool(message["is_error"])
                        ?? false
                    events.append(.subagentUpsert(.finished(
                        id: callID,
                        name: tracked.name,
                        task: tracked.task,
                        isError: isError,
                        timestamp: resolvedTimestamp
                    )))
                }
                events.append(.sessionStatus(.running))

            default:
                break
            }

        case "custom", "subagent_start", "subagent_stop", "subagent_update":
            let customType = (type == "custom" ? AdapterJSON.string(obj["customType"]) : type)?.lowercased()
            let data = (obj["data"] as? [String: Any]) ?? obj
            guard let id = AdapterJSON.firstString(in: data, keys: ["id", "subagentId"]) else {
                return []
            }
            let name = AdapterJSON.firstString(in: data, keys: ["name", "agent"])
            let task = AdapterJSON.compactSummary(
                AdapterJSON.firstString(in: data, keys: ["task", "description"])
            )
            let activity = AdapterJSON.compactSummary(AdapterJSON.string(data["activity"]), maxLength: 60)
            let explicitError = AdapterJSON.bool(data["isError"]) ?? AdapterJSON.bool(data["is_error"])

            if customType == "subagent_stop" {
                let parsed = PiLogAdapter.parseSubagentState(AdapterJSON.string(data["state"]))
                events.append(.subagentUpsert(.finished(
                    id: id,
                    name: name,
                    task: task,
                    activity: activity,
                    isError: explicitError ?? parsed?.isError ?? false,
                    timestamp: timestamp
                )))
            } else if customType == "subagent_start" || customType == "subagent_update" {
                let parsed = PiLogAdapter.parseSubagentState(AdapterJSON.string(data["state"]))
                let isError = explicitError ?? parsed?.isError ?? false
                if parsed?.isFinished == true || isError {
                    events.append(.subagentUpsert(.finished(
                        id: id,
                        name: name,
                        task: task,
                        activity: activity,
                        isError: isError,
                        timestamp: timestamp
                    )))
                } else if let parsed {
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: id,
                        name: name,
                        task: task,
                        activity: activity,
                        status: parsed.status,
                        isFinished: false,
                        isError: false,
                        timestamp: timestamp
                    )))
                } else if customType == "subagent_start" {
                    events.append(.subagentUpsert(.started(
                        id: id,
                        name: name,
                        task: task,
                        activity: activity,
                        timestamp: timestamp
                    )))
                } else {
                    // Activity-only `subagent_update` without an explicit `state`:
                    // preserve existing status and finished state.
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: id,
                        name: name,
                        task: task,
                        activity: activity,
                        status: nil,
                        isFinished: nil,
                        isError: false,
                        timestamp: timestamp
                    )))
                }
            }

        case "session_info":
            if let name = AdapterJSON.compactSummary(
                AdapterJSON.firstString(in: obj, keys: ["name", "title"]),
                maxLength: 120
            ) {
                events.append(.sessionTitle(name))
            }

        default:
            break
        }

        return events
    }

    private func nextSequenceID(prefix: String) -> String {
        sequence += 1
        return "\(prefix)-\(sequence)"
    }
}
