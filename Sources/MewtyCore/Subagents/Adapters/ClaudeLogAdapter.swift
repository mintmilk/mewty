import Foundation

/// Log adapter for Claude Code transcripts:
/// - Main session: `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`
///   Tracks `Agent` / `Task` tool invocations, synchronous `tool_result` completion,
///   background `async_launched` launches (`toolUseResult.agentId`), `<task-notification>`
///   completion envelopes, and `agent_progress` updates.
/// - Subagents dir: `~/.claude/projects/<encoded-cwd>/<session-id>/subagents/`
///   Tracks `agent-<id>.jsonl` live tool execution / `AskUserQuestion` / `end_turn`
///   and `agent-<id>.meta.json` (`agentType`, `description`, `toolUseId`, `finished`).
public struct ClaudeLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .claude

    public init() {}

    public func subagentsDirectory(forMainTranscriptPath mainPath: String) -> String? {
        let url = URL(fileURLWithPath: mainPath)
        guard url.pathExtension == "jsonl" else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, !stem.hasPrefix("agent-") else { return nil }
        return url
            .deletingLastPathComponent()
            .appendingPathComponent(stem, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
            .path
    }

    public func isRelevantSubagentFile(_ fileName: String) -> Bool {
        guard fileName.hasPrefix("agent-") else { return false }
        return fileName.hasSuffix(".jsonl") || fileName.hasSuffix(".meta.json")
    }

    public func isSubagentMetadataFile(_ fileName: String) -> Bool {
        fileName.hasPrefix("agent-") && fileName.hasSuffix(".meta.json")
    }

    public func subagentID(forSubagentFileName fileName: String) -> String? {
        guard fileName.hasPrefix("agent-") else { return nil }
        if fileName.hasSuffix(".jsonl") {
            let trimmed = String(fileName.dropFirst("agent-".count).dropLast(".jsonl".count))
            return trimmed.isEmpty ? nil : trimmed
        }
        if fileName.hasSuffix(".meta.json") {
            let trimmed = String(fileName.dropFirst("agent-".count).dropLast(".meta.json".count))
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    public func parseMainTranscriptLine(
        _ line: String,
        state: inout AdapterParseState
    ) -> [LogStreamEvent] {
        // Fast pre-filter for high-throughput >10MB JSONL scanning:
        // skip bulky api-request/file-history/snapshot lines without full JSON parsing.
        if !line.contains("\"assistant\"")
            && !line.contains("\"user\"")
            && !line.contains("\"queue-operation\"")
            && !line.contains("\"progress\"")
        {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line) else { return [] }
        guard let type = AdapterJSON.string(obj["type"]) else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        switch type {
        case "assistant":
            guard (obj["isSidechain"] as? Bool) != true else { return [] }
            guard let message = obj["message"] as? [String: Any] else { return [] }
            var sawToolUse = false
            var sawAskUser = false

            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks where (block["type"] as? String) == "tool_use" {
                    sawToolUse = true
                    let toolName = AdapterJSON.string(block["name"]) ?? ""
                    if toolName == "AskUserQuestion" {
                        sawAskUser = true
                    }
                    guard toolName == "Agent" || toolName == "Task" else { continue }
                    guard let callID = AdapterJSON.string(block["id"]) else { continue }

                    let input = block["input"] as? [String: Any] ?? [:]
                    let name = AdapterJSON.string(input["subagent_type"])
                        ?? AdapterJSON.string(input["name"])
                        ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.string(input["description"])
                            ?? AdapterJSON.string(input["prompt"])
                    )
                    let isAsync = AdapterJSON.bool(input["run_in_background"]) ?? false

                    state.trackedCalls[callID] = AdapterParseState.TrackedCall(
                        id: callID,
                        name: name,
                        task: task,
                        agentID: nil,
                        isAsync: isAsync
                    )
                    state.knownSubagentIDs.insert(callID)

                    events.append(.subagentUpsert(SubagentUpdate(
                        id: callID,
                        name: name,
                        task: task,
                        status: .running,
                        isFinished: false,
                        timestamp: timestamp
                    )))
                }
            }

            let stopReason = AdapterJSON.string(message["stop_reason"])
            if sawAskUser {
                events.append(.sessionStatus(.waitingInput))
            } else if sawToolUse || stopReason == "tool_use" {
                events.append(.sessionStatus(.running))
            } else if stopReason == "end_turn" {
                events.append(.sessionStatus(.idle))
            }

        case "user":
            guard (obj["isSidechain"] as? Bool) != true else { return [] }
            let message = obj["message"] as? [String: Any]
            let content = message?["content"]

            // 1. Background subagent `<task-notification>` delivered as user message.
            if let text = content as? String, text.contains("<task-notification>") {
                if let update = parseTaskNotification(text, timestamp: timestamp, state: &state) {
                    events.append(.subagentUpsert(update))
                }
                return events
            }

            // 2. `tool_result` blocks matching previously spawned `Agent` / `Task` calls.
            var sawAnyToolResult = false
            if let blocks = content as? [[String: Any]] {
                let topResult = obj["toolUseResult"] as? [String: Any]
                for block in blocks where (block["type"] as? String) == "tool_result" {
                    sawAnyToolResult = true
                    guard let callID = AdapterJSON.string(block["tool_use_id"]) else { continue }

                    let tracked = state.trackedCalls[callID]
                    let resultAgentID = topResult.flatMap { AdapterJSON.string($0["agentId"]) }
                    let resultStatus = topResult.flatMap { AdapterJSON.string($0["status"]) }?.lowercased()
                    let isAsyncLaunch = (topResult.flatMap { AdapterJSON.bool($0["isAsync"]) } ?? false)
                        || resultStatus == "async_launched"

                    guard tracked != nil || resultAgentID != nil else { continue }

                    let canonicalID = resultAgentID ?? tracked?.agentID ?? callID
                    let aliases = canonicalID == callID ? [] : [callID]
                    let derivedTranscript = derivedSubagentTranscriptPath(
                        agentID: resultAgentID,
                        mainTranscriptPath: state.mainTranscriptPath
                    )
                    let description = topResult.flatMap { AdapterJSON.compactSummary(AdapterJSON.string($0["description"])) }
                        ?? tracked?.task

                    if var updatedCall = tracked {
                        updatedCall.agentID = canonicalID
                        updatedCall.isAsync = updatedCall.isAsync || isAsyncLaunch
                        state.trackedCalls[callID] = updatedCall
                    }
                    state.knownSubagentIDs.insert(canonicalID)

                    if isAsyncLaunch {
                        // Background subagent was just launched — keep running and bind its agentId & transcript!
                        events.append(.subagentUpsert(SubagentUpdate(
                            id: canonicalID,
                            aliasIDs: aliases,
                            name: tracked?.name,
                            task: description,
                            status: .running,
                            isFinished: false,
                            transcriptPath: derivedTranscript,
                            timestamp: timestamp
                        )))
                    } else {
                        let isError = (AdapterJSON.bool(block["is_error"]) ?? false)
                            || resultStatus == "error"
                            || resultStatus == "failed"
                        events.append(.subagentUpsert(SubagentUpdate(
                            id: canonicalID,
                            aliasIDs: aliases,
                            name: tracked?.name,
                            task: description,
                            status: .idle,
                            isFinished: true,
                            isError: isError,
                            transcriptPath: derivedTranscript,
                            timestamp: timestamp
                        )))
                    }
                }
            }

            if sawAnyToolResult {
                events.append(.sessionStatus(.running))
            }

        case "queue-operation":
            if let content = AdapterJSON.string(obj["content"]),
               content.contains("<task-notification>"),
               let update = parseTaskNotification(content, timestamp: timestamp, state: &state)
            {
                events.append(.subagentUpsert(update))
            }

        case "progress":
            if let data = obj["data"] as? [String: Any],
               AdapterJSON.string(data["type"]) == "agent_progress"
            {
                let agentID = AdapterJSON.string(data["agentId"])
                let parentToolUseID = AdapterJSON.string(obj["parentToolUseID"])
                    ?? AdapterJSON.string(data["parentToolUseID"])
                guard let primaryID = agentID ?? parentToolUseID else { return [] }
                let aliases = (agentID != nil && parentToolUseID != nil && agentID != parentToolUseID)
                    ? [parentToolUseID!]
                    : []
                let activity = extractProgressActivity(from: data)
                let derivedTranscript = derivedSubagentTranscriptPath(
                    agentID: agentID,
                    mainTranscriptPath: state.mainTranscriptPath
                )
                events.append(.subagentUpsert(SubagentUpdate(
                    id: primaryID,
                    aliasIDs: aliases,
                    activity: activity,
                    status: .running,
                    isFinished: false,
                    transcriptPath: derivedTranscript,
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
        if !line.contains("\"assistant\"") && !line.contains("\"user\"") {
            return []
        }
        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let resolvedID = AdapterJSON.string(obj["agentId"]) ?? subagentID
        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()

        switch type {
        case "assistant":
            guard let message = obj["message"] as? [String: Any] else { return [] }
            let stopReason = AdapterJSON.string(message["stop_reason"])

            if let blocks = message["content"] as? [[String: Any]] {
                var latestToolActivity: String?
                var asksUser = false
                for block in blocks where (block["type"] as? String) == "tool_use" {
                    let toolName = AdapterJSON.string(block["name"]) ?? ""
                    if toolName == "AskUserQuestion" {
                        asksUser = true
                    } else if !toolName.isEmpty {
                        latestToolActivity = Self.formatToolActivity(
                            toolName: toolName,
                            input: block["input"] as? [String: Any]
                        )
                    }
                }
                if asksUser {
                    return [.subagentUpsert(SubagentUpdate(
                        id: resolvedID,
                        activity: "Waiting for input",
                        status: .waitingInput,
                        isFinished: false,
                        transcriptPath: transcriptPath,
                        timestamp: timestamp
                    ))]
                }
                if let latestToolActivity {
                    return [.subagentUpsert(SubagentUpdate(
                        id: resolvedID,
                        activity: latestToolActivity,
                        status: .running,
                        isFinished: false,
                        transcriptPath: transcriptPath,
                        timestamp: timestamp
                    ))]
                }
            }

            if stopReason == "end_turn" {
                return [.subagentUpsert(SubagentUpdate(
                    id: resolvedID,
                    status: .idle,
                    isFinished: true,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

        case "user":
            guard let message = obj["message"] as? [String: Any] else { return [] }
            if let blocks = message["content"] as? [[String: Any]],
               blocks.contains(where: { ($0["type"] as? String) == "tool_result" })
            {
                return [.subagentUpsert(SubagentUpdate(
                    id: resolvedID,
                    status: .running,
                    isFinished: false,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

        default:
            break
        }

        return []
    }

    public func parseSubagentMetadataFile(at path: String, subagentID: String) -> [LogStreamEvent] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }

        let name = AdapterJSON.string(obj["agentType"]) ?? AdapterJSON.string(obj["name"])
        let task = AdapterJSON.compactSummary(AdapterJSON.string(obj["description"]))
        let toolUseID = AdapterJSON.string(obj["toolUseId"]) ?? AdapterJSON.string(obj["tool_use_id"])
        let finished = AdapterJSON.bool(obj["finished"])

        let jsonlPath = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .appendingPathComponent("agent-\(subagentID).jsonl")
            .path

        let aliases = toolUseID.map { [$0] } ?? []
        let status: AgentStatus? = finished.map { $0 ? .idle : .running }

        return [.subagentUpsert(SubagentUpdate(
            id: subagentID,
            aliasIDs: aliases,
            name: name,
            task: task,
            status: status,
            isFinished: finished,
            transcriptPath: jsonlPath,
            timestamp: Date()
        ))]
    }

    public func discoverLatestTranscript(
        workingDirectory: String,
        claudeConfigDir: String?,
        codexHomeDir _: String?,
        homeDirectory: URL
    ) -> URL? {
        PromptTranscriptReader.discoverLatestTranscript(
            agentKind: .claude,
            workingDirectory: workingDirectory,
            claudeConfigDir: claudeConfigDir,
            homeDirectory: homeDirectory
        )
    }

    // MARK: - Private Helpers

    private func parseTaskNotification(
        _ text: String,
        timestamp: Date,
        state: inout AdapterParseState
    ) -> SubagentUpdate? {
        let taskID = AdapterJSON.extractXMLTag("task-id", from: text)
        let toolUseID = AdapterJSON.extractXMLTag("tool-use-id", from: text)
        guard let primaryID = taskID ?? toolUseID else { return nil }

        let rawStatus = AdapterJSON.extractXMLTag("status", from: text)?.lowercased() ?? "completed"
        let isRunning = (rawStatus == "running" || rawStatus == "in_progress")
        let isError = (rawStatus == "failed" || rawStatus == "error")
        let summary = AdapterJSON.compactSummary(AdapterJSON.extractXMLTag("summary", from: text))

        let aliases = (taskID != nil && toolUseID != nil && taskID != toolUseID) ? [toolUseID!] : []
        let tracked = toolUseID.flatMap { state.trackedCalls[$0] }
        let transcriptPath = derivedSubagentTranscriptPath(
            agentID: taskID,
            mainTranscriptPath: state.mainTranscriptPath
        )

        return SubagentUpdate(
            id: primaryID,
            aliasIDs: aliases,
            name: tracked?.name,
            task: tracked?.task ?? summary,
            status: isRunning ? .running : .idle,
            isFinished: !isRunning,
            isError: isError,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }

    private func derivedSubagentTranscriptPath(agentID: String?, mainTranscriptPath: String) -> String? {
        guard let agentID, !agentID.isEmpty,
              let dir = subagentsDirectory(forMainTranscriptPath: mainTranscriptPath)
        else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
            .appendingPathComponent("agent-\(agentID).jsonl")
            .path
    }

    private func extractProgressActivity(from data: [String: Any]) -> String? {
        if let msg = data["message"] as? [String: Any],
           let inner = msg["message"] as? [String: Any],
           let blocks = inner["content"] as? [[String: Any]]
        {
            for block in blocks.reversed() where (block["type"] as? String) == "tool_use" {
                if let name = AdapterJSON.string(block["name"]) {
                    return Self.formatToolActivity(toolName: name, input: block["input"] as? [String: Any])
                }
            }
        }
        return nil
    }

    private static func formatToolActivity(toolName: String, input: [String: Any]?) -> String {
        guard let input else { return toolName }
        switch toolName {
        case "Bash":
            if let desc = AdapterJSON.compactSummary(AdapterJSON.string(input["description"]), maxLength: 48) {
                return desc
            }
            if let cmd = AdapterJSON.compactSummary(AdapterJSON.string(input["command"]), maxLength: 40) {
                return "Bash: \(cmd)"
            }
        case "Read", "Edit", "Write":
            if let path = AdapterJSON.string(input["file_path"]) {
                return "\(toolName) \((path as NSString).lastPathComponent)"
            }
        case "Grep", "Glob":
            if let pattern = AdapterJSON.compactSummary(AdapterJSON.string(input["pattern"]), maxLength: 36) {
                return "\(toolName) \(pattern)"
            }
        default:
            break
        }
        return toolName
    }
}
