import Foundation

/// Log adapter for Pi (`pi-coding-agent`) session transcripts:
/// `~/.pi/agent/sessions/--<encoded-cwd>--/*.jsonl`
///
/// Tracks:
/// - `message` assistant `toolCall` / `tool_use` blocks invoking subagent extensions
///   (`subagent`, `task`, `agent`, `spawn_agent`, `delegate`, `dispatch_agent`).
/// - Matching `toolResult` messages to mark subagents finished (including `isError`).
/// - `stopReason` (`toolUse` -> `.running`, `stop` / `end_turn` -> `.idle`).
/// - Custom extension subagent lifecycle entries (`subagent_start` / `subagent_stop`).
public struct PiLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .pi

    private static let subagentToolNames: Set<String> = [
        "subagent", "task", "agent", "spawn_agent", "delegate", "dispatch_agent",
    ]

    public init() {}

    public func parseMainTranscriptLine(
        _ line: String,
        state: inout AdapterParseState
    ) -> [LogStreamEvent] {
        if !line.contains("\"message\"") && !line.contains("subagent") {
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

            switch role {
            case "assistant":
                let blocks = message["content"] as? [[String: Any]] ?? []
                var sawToolCall = false
                for block in blocks {
                    let bType = AdapterJSON.string(block["type"])
                    guard bType == "toolCall" || bType == "tool_use" else { continue }
                    sawToolCall = true

                    let rawName = AdapterJSON.string(block["name"]) ?? ""
                    guard Self.subagentToolNames.contains(rawName.lowercased()) else { continue }
                    let callID = AdapterJSON.string(block["id"]) ?? state.nextSequenceID(prefix: "pi-sub")
                    let args = (block["arguments"] as? [String: Any])
                        ?? (block["input"] as? [String: Any])
                        ?? (AdapterJSON.parseEmbeddedJSON(block["arguments"]) as? [String: Any])
                        ?? [:]

                    let subName = AdapterJSON.string(args["agent"])
                        ?? AdapterJSON.string(args["role"])
                        ?? AdapterJSON.string(args["subagent_type"])
                        ?? AdapterJSON.string(args["name"])
                        ?? rawName
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.string(args["task"])
                            ?? AdapterJSON.string(args["description"])
                            ?? AdapterJSON.string(args["prompt"])
                    )
                    state.trackedCalls[callID] = AdapterParseState.TrackedCall(
                        id: callID,
                        name: subName,
                        task: task
                    )
                    state.knownSubagentIDs.insert(callID)
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: callID,
                        name: subName,
                        task: task,
                        status: .running,
                        isFinished: false,
                        timestamp: timestamp
                    )))
                }

                let stopReason = AdapterJSON.string(message["stopReason"])
                    ?? AdapterJSON.string(message["stop_reason"])
                if sawToolCall || stopReason == "toolUse" || stopReason == "tool_use" {
                    events.append(.sessionStatus(.running))
                } else if stopReason == "stop" || stopReason == "end_turn" {
                    events.append(.sessionStatus(.idle))
                }

            case "toolResult":
                let callID = AdapterJSON.string(message["toolCallId"])
                    ?? AdapterJSON.string(message["tool_use_id"])
                    ?? AdapterJSON.string(obj["toolCallId"])
                if let callID, let tracked = state.trackedCalls[callID] {
                    let isError = AdapterJSON.bool(message["isError"]) ?? false
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: tracked.agentID ?? callID,
                        name: tracked.name,
                        task: tracked.task,
                        status: .idle,
                        isFinished: true,
                        isError: isError,
                        timestamp: timestamp
                    )))
                }
                events.append(.sessionStatus(.running))

            default:
                break
            }

        case "custom", "subagent_start", "subagent_stop", "subagent_update":
            let customType = (type == "custom" ? AdapterJSON.string(obj["customType"]) : type)?.lowercased()
            let data = (obj["data"] as? [String: Any]) ?? obj
            guard let id = AdapterJSON.string(data["id"]) ?? AdapterJSON.string(data["subagentId"]) else {
                return []
            }
            let name = AdapterJSON.string(data["name"]) ?? AdapterJSON.string(data["agent"])
            let task = AdapterJSON.compactSummary(AdapterJSON.string(data["task"]) ?? AdapterJSON.string(data["description"]))
            if customType == "subagent_stop" {
                let isError = AdapterJSON.bool(data["isError"]) ?? false
                events.append(.subagentUpsert(SubagentUpdate(
                    id: id,
                    name: name,
                    task: task,
                    status: .idle,
                    isFinished: true,
                    isError: isError,
                    timestamp: timestamp
                )))
            } else if customType == "subagent_start" || customType == "subagent_update" {
                let stateStr = AdapterJSON.string(data["state"])?.lowercased()
                let status: AgentStatus = (stateStr == "waiting_input") ? .waitingInput : .running
                events.append(.subagentUpsert(SubagentUpdate(
                    id: id,
                    name: name,
                    task: task,
                    status: status,
                    isFinished: false,
                    timestamp: timestamp
                )))
            }

        default:
            break
        }

        return events
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        var dummyState = AdapterParseState(mainTranscriptPath: transcriptPath)
        let parsed = parseMainTranscriptLine(line, state: &dummyState)
        for event in parsed {
            if case let .sessionStatus(status) = event {
                return [.subagentUpsert(SubagentUpdate(
                    id: subagentID,
                    status: status,
                    isFinished: status == .idle,
                    transcriptPath: transcriptPath,
                    timestamp: Date()
                ))]
            }
        }
        return []
    }

    public func discoverLatestTranscript(
        workingDirectory: String,
        claudeConfigDir _: String?,
        codexHomeDir _: String?,
        homeDirectory: URL
    ) -> URL? {
        PromptTranscriptReader.discoverLatestTranscript(
            agentKind: .pi,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        )
    }
}
