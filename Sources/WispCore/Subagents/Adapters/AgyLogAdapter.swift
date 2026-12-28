import Foundation

/// Log adapter for Antigravity (`agy`) transcripts:
/// `~/.gemini/antigravity-cli/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`
///
/// Tracks:
/// - `PLANNER_RESPONSE.tool_calls`: `invoke_subagent`, `swarm` (`add`/`kill`),
///   `send_message`, `manage_subagents` (`kill`/`kill_all`).
/// - `GENERIC` tool outputs: `"Created the following subagent: { ... }"` (binding real
///   `conversationId` + child `transcript.jsonl`) and `"You have N active subagent(s): [...]"`.
/// - Incoming subagent replies (`[Message] ... sender=<conversationId>`).
/// - Child subagent `transcript.jsonl` incremental tool calls (`ask_question` -> `.waitingInput`).
public struct AgyLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .agy

    public init() {}

    public func parseMainTranscriptLine(
        _ line: String,
        state: inout AdapterParseState
    ) -> [LogStreamEvent] {
        guard let obj = AdapterJSON.parseObject(line) else { return [] }
        let timestamp = AdapterJSON.parseTimestamp(obj["created_at"] ?? obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        if let type = AdapterJSON.string(obj["type"]) {
            switch type {
            case "PLANNER_RESPONSE":
                let toolCalls = obj["tool_calls"] as? [[String: Any]] ?? []
                if toolCalls.isEmpty {
                    if AdapterJSON.string(obj["status"]) == "DONE" {
                        events.append(.sessionStatus(.idle))
                    }
                } else {
                    var asksUser = false
                    for call in toolCalls {
                        let name = AdapterJSON.string(call["name"]) ?? ""
                        let args = call["args"] as? [String: Any] ?? [:]

                        switch name {
                        case "invoke_subagent":
                            let role = AdapterJSON.unquoteJSONString(args["Role"])
                            let typeName = AdapterJSON.unquoteJSONString(args["TypeName"])
                            let prompt = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["Prompt"]))
                            let tempID = state.nextSequenceID(prefix: "agy-sub")
                            let displayName = role ?? typeName ?? "Subagent"
                            state.pendingInvocations.append(
                                AdapterParseState.PendingInvocation(
                                    tempID: tempID,
                                    role: role,
                                    typeName: typeName,
                                    task: prompt
                                )
                            )
                            state.knownSubagentIDs.insert(tempID)
                            events.append(.subagentUpsert(SubagentUpdate(
                                id: tempID,
                                name: displayName,
                                task: prompt,
                                status: .running,
                                isFinished: false,
                                timestamp: timestamp
                            )))

                        case "swarm":
                            events.append(contentsOf: parseSwarmToolCall(args: args, timestamp: timestamp, state: &state))

                        case "send_message":
                            if let recipient = AdapterJSON.unquoteJSONString(args["Recipient"]),
                               !recipient.isEmpty
                            {
                                let msgPreview = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["Message"]), maxLength: 60)
                                state.knownSubagentIDs.insert(recipient)
                                events.append(.subagentUpsert(SubagentUpdate(
                                    id: recipient,
                                    activity: msgPreview,
                                    status: .running,
                                    isFinished: false,
                                    transcriptPath: siblingTranscriptPath(
                                        forConversationID: recipient,
                                        mainTranscriptPath: state.mainTranscriptPath
                                    ),
                                    timestamp: timestamp
                                )))
                            }

                        case "manage_subagents":
                            let action = AdapterJSON.unquoteJSONString(args["Action"])?.lowercased()
                            if action == "kill_all" {
                                events.append(.subagentMarkAllFinished(timestamp))
                            } else if action == "kill" {
                                let ids = parseStringArrayArg(args["ConversationIds"])
                                for cid in ids {
                                    events.append(.subagentUpsert(SubagentUpdate(
                                        id: cid,
                                        status: .idle,
                                        isFinished: true,
                                        timestamp: timestamp
                                    )))
                                }
                            }

                        case "ask_question":
                            asksUser = true

                        default:
                            break
                        }
                    }
                    events.append(.sessionStatus(asksUser ? .waitingInput : .running))
                }

            case "GENERIC", "USER_INPUT", "SYSTEM_MESSAGE":
                if let content = obj["content"] as? String {
                    events.append(contentsOf: parseGenericContent(content, timestamp: timestamp, state: &state))
                }

            default:
                break
            }
        }

        // Also support alternate `parts[].functionCall` format if encountered.
        if let parts = obj["parts"] as? [[String: Any]] {
            for part in parts {
                if let fc = part["functionCall"] as? [String: Any],
                   AdapterJSON.string(fc["name"]) == "invoke_subagent"
                {
                    let args = fc["args"] as? [String: Any] ?? [:]
                    let callID = AdapterJSON.string(fc["id"]) ?? state.nextSequenceID(prefix: "agy-sub")
                    let role = AdapterJSON.unquoteJSONString(args["Role"]) ?? AdapterJSON.unquoteJSONString(args["TypeName"]) ?? "Subagent"
                    let task = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["Prompt"]))
                    state.knownSubagentIDs.insert(callID)
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: callID,
                        name: role,
                        task: task,
                        status: .running,
                        isFinished: false,
                        timestamp: timestamp
                    )))
                }
            }
        }

        return events
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        guard let obj = AdapterJSON.parseObject(line),
              AdapterJSON.string(obj["type"]) == "PLANNER_RESPONSE"
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["created_at"] ?? obj["timestamp"]) ?? Date()
        let toolCalls = obj["tool_calls"] as? [[String: Any]] ?? []

        if toolCalls.isEmpty {
            if AdapterJSON.string(obj["status"]) == "DONE" {
                return [.subagentUpsert(SubagentUpdate(
                    id: subagentID,
                    status: .idle,
                    isFinished: true,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }
            return []
        }

        var asksUser = false
        var latestTool: String?
        for call in toolCalls {
            let name = AdapterJSON.string(call["name"]) ?? ""
            if name == "ask_question" {
                asksUser = true
            } else if !name.isEmpty {
                latestTool = name
            }
        }

        return [.subagentUpsert(SubagentUpdate(
            id: subagentID,
            activity: asksUser ? "Waiting for input" : latestTool,
            status: asksUser ? .waitingInput : .running,
            isFinished: false,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        ))]
    }

    public func discoverLatestTranscript(
        workingDirectory: String,
        claudeConfigDir _: String?,
        codexHomeDir _: String?,
        homeDirectory: URL
    ) -> URL? {
        let brainDir = homeDirectory.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: brainDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let targetCwd = AdapterJSON.normalizePath(workingDirectory)
        let cutoff = Date().addingTimeInterval(-60 * 60 * 24 * 3)

        // Sort candidate brain dirs by most recently modified (bounded to top 20 for instant lookup).
        let candidates: [(url: URL, date: Date)] = entries.compactMap { dirURL in
            let transcript = dirURL.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let vals = try? transcript.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff
            else { return nil }
            return (transcript, modified)
        }
        .sorted { $0.date > $1.date }

        for candidate in candidates.prefix(20) {
            if transcriptMentionsWorkspace(candidate.url, workingDirectory: targetCwd) {
                return candidate.url
            }
        }
        return nil
    }

    // MARK: - Private Helpers

    private func parseSwarmToolCall(
        args: [String: Any],
        timestamp: Date,
        state: inout AdapterParseState
    ) -> [LogStreamEvent] {
        guard let action = AdapterJSON.unquoteJSONString(args["action"])?.lowercased(),
              let baseName = AdapterJSON.unquoteJSONString(args["name"])
        else { return [] }

        switch action {
        case "add":
            let brief = AdapterJSON.compactSummary(AdapterJSON.unquoteJSONString(args["brief"]))
            let tasks = parseStringArrayArg(args["tasks"])
            if !tasks.isEmpty {
                return tasks.enumerated().map { idx, slice in
                    let workerName = "\(baseName)-\(idx + 1)"
                    state.knownSubagentIDs.insert(workerName)
                    return .subagentUpsert(SubagentUpdate(
                        id: workerName,
                        name: workerName,
                        task: AdapterJSON.compactSummary(slice) ?? brief,
                        status: .running,
                        isFinished: false,
                        timestamp: timestamp
                    ))
                }
            }
            state.knownSubagentIDs.insert(baseName)
            return [.subagentUpsert(SubagentUpdate(
                id: baseName,
                name: baseName,
                task: brief,
                status: .running,
                isFinished: false,
                timestamp: timestamp
            ))]

        case "kill":
            return [.subagentUpsert(SubagentUpdate(
                id: baseName,
                status: .idle,
                isFinished: true,
                timestamp: timestamp
            ))]

        default:
            return []
        }
    }

    private func parseGenericContent(
        _ content: String,
        timestamp: Date,
        state: inout AdapterParseState
    ) -> [LogStreamEvent] {
        var events: [LogStreamEvent] = []

        // 1. `Created the following subagent:\n{ "conversationId": "...", "role": "...", "type": "..." }`
        if let marker = content.range(of: "Created the following subagent:") {
            let tail = String(content[marker.upperBound...])
            if let dict = extractFirstJSONObject(in: tail),
               let cid = AdapterJSON.string(dict["conversationId"])
            {
                let role = AdapterJSON.string(dict["role"])
                let typeName = AdapterJSON.string(dict["type"])
                let matchedPending = popMatchingPending(role: role, typeName: typeName, state: &state)
                let aliases = matchedPending.map { [$0.tempID] } ?? []
                let childTranscript = siblingTranscriptPath(
                    forConversationID: cid,
                    mainTranscriptPath: state.mainTranscriptPath
                )
                state.knownSubagentIDs.insert(cid)
                events.append(.subagentUpsert(SubagentUpdate(
                    id: cid,
                    aliasIDs: aliases,
                    name: role ?? matchedPending?.role ?? typeName ?? "Subagent",
                    task: matchedPending?.task,
                    status: .running,
                    isFinished: false,
                    transcriptPath: childTranscript,
                    timestamp: timestamp
                )))
            }
        }

        // 2. `You have N active subagent(s):\n[{"role":...,"type":...,"conversationId":...,"state":...}]`
        if let marker = content.range(of: "active subagent(s):") {
            let tail = String(content[marker.upperBound...])
            if let array = extractFirstJSONArray(in: tail) {
                for item in array {
                    guard let cid = AdapterJSON.string(item["conversationId"]) else { continue }
                    let role = AdapterJSON.string(item["role"]) ?? AdapterJSON.string(item["type"])
                    let rawState = AdapterJSON.string(item["state"])?.lowercased()
                    let status: AgentStatus
                    let finished: Bool
                    switch rawState {
                    case "waiting", "blocked", "waiting_input":
                        status = .waitingInput
                        finished = false
                    case "done", "completed", "stopped", "killed", "idle":
                        status = .idle
                        finished = (rawState != "idle")
                    default:
                        status = .running
                        finished = false
                    }
                    state.knownSubagentIDs.insert(cid)
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: cid,
                        name: role,
                        status: status,
                        isFinished: finished,
                        transcriptPath: siblingTranscriptPath(
                            forConversationID: cid,
                            mainTranscriptPath: state.mainTranscriptPath
                        ),
                        timestamp: timestamp
                    )))
                }
            }
        }

        // 3. Incoming `[Message] ... sender=<conversationId>` notification from a subagent.
        if content.contains("[Message]"),
           let senderRange = content.range(of: "sender=")
        {
            let afterSender = content[senderRange.upperBound...]
            let senderID = String(afterSender.prefix { !$0.isWhitespace })
            // Ignore background shell tasks (`<convId>/task-123`) unless tracked as a subagent.
            if !senderID.isEmpty, !senderID.contains("/task-"),
               state.knownSubagentIDs.contains(senderID)
            {
                let lower = content.lowercased()
                let isBlocked = lower.contains("blocked") || lower.contains("need your input") || lower.contains("clarification")
                events.append(.subagentUpsert(SubagentUpdate(
                    id: senderID,
                    status: isBlocked ? .waitingInput : .idle,
                    isFinished: !isBlocked,
                    timestamp: timestamp
                )))
            }
        }

        return events
    }

    private func popMatchingPending(
        role: String?,
        typeName: String?,
        state: inout AdapterParseState
    ) -> AdapterParseState.PendingInvocation? {
        guard !state.pendingInvocations.isEmpty else { return nil }
        if let role,
           let idx = state.pendingInvocations.firstIndex(where: { $0.role == role })
        {
            return state.pendingInvocations.remove(at: idx)
        }
        if let typeName,
           let idx = state.pendingInvocations.firstIndex(where: { $0.typeName == typeName })
        {
            return state.pendingInvocations.remove(at: idx)
        }
        return state.pendingInvocations.removeFirst()
    }

    private func siblingTranscriptPath(
        forConversationID conversationID: String,
        mainTranscriptPath: String
    ) -> String? {
        guard !conversationID.isEmpty, !mainTranscriptPath.isEmpty else { return nil }
        guard let brainRange = mainTranscriptPath.range(of: "/brain/") else { return nil }
        let brainRoot = String(mainTranscriptPath[..<brainRange.upperBound])
        return "\(brainRoot)\(conversationID)/.system_generated/logs/transcript.jsonl"
    }

    private func parseStringArrayArg(_ raw: Any?) -> [String] {
        if let arr = raw as? [String] {
            return arr.compactMap { AdapterJSON.unquoteJSONString($0) }
        }
        if let parsed = AdapterJSON.parseEmbeddedJSON(raw) as? [String] {
            return parsed.compactMap { AdapterJSON.unquoteJSONString($0) }
        }
        return []
    }

    private func extractFirstJSONObject(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start <= end
        else { return nil }
        let slice = String(text[start ... end])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func extractFirstJSONArray(in text: String) -> [[String: Any]]? {
        guard let start = text.firstIndex(of: "["),
              let end = text.lastIndex(of: "]"),
              start <= end
        else { return nil }
        let slice = String(text[start ... end])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    }

    private func transcriptMentionsWorkspace(_ url: URL, workingDirectory: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        // Read only first 16KB to keep discovery instantaneous.
        guard let prefixData = try? handle.read(upToCount: 16 * 1024),
              let prefixText = String(data: prefixData, encoding: .utf8)
        else { return false }
        return prefixText.contains(workingDirectory)
    }
}
