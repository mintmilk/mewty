import Foundation

/// Log adapter for OpenAI Codex CLI transcripts (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`).
///
/// Tracks:
/// - `event_msg`: `task_started`, `task_complete`, `turn_aborted`,
///   `exec_approval_request`, `apply_patch_approval_request`, and `collab_agent_*` events.
/// - `response_item`: `function_call` (`spawn_agent` / `subagent` / `agent` / `task` /
///   `send_input` / `close_agent`) and `function_call_output` correlation.
public struct CodexLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .codex

    private static let spawnToolNames: Set<String> = [
        "spawn_agent", "agent", "subagent", "task", "delegate",
    ]

    public init() {}

    public func parseMainTranscriptLine(
        _ line: String,
        state: inout AdapterParseState
    ) -> [LogStreamEvent] {
        if !line.contains("\"event_msg\"") && !line.contains("\"response_item\"") {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"]),
              let payload = obj["payload"] as? [String: Any]
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        switch type {
        case "event_msg":
            guard let payloadType = AdapterJSON.string(payload["type"]) else { return [] }
            switch payloadType {
            case "task_started":
                events.append(.sessionStatus(.running))

            case "task_complete", "turn_aborted":
                events.append(.sessionStatus(.idle))

            case "exec_approval_request", "apply_patch_approval_request":
                events.append(.sessionStatus(.waitingInput))

            case "collab_agent_spawn_begin", "collab_agent_spawn_end", "agent_spawned":
                let callID = AdapterJSON.string(payload["call_id"])
                let agentID = AdapterJSON.string(payload["new_thread_id"])
                    ?? AdapterJSON.string(payload["agent_id"])
                    ?? AdapterJSON.string(payload["receiver_thread_id"])
                    ?? callID
                if let primaryID = agentID {
                    let aliases = (callID != nil && callID != primaryID) ? [callID!] : []
                    let name = AdapterJSON.string(payload["new_agent_nickname"])
                        ?? AdapterJSON.string(payload["new_agent_role"])
                        ?? AdapterJSON.string(payload["agent_role"])
                        ?? AdapterJSON.string(payload["agent_type"])
                        ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.string(payload["prompt"]) ?? AdapterJSON.string(payload["message"])
                    )
                    state.knownSubagentIDs.insert(primaryID)
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: primaryID,
                        aliasIDs: aliases,
                        name: name,
                        task: task,
                        status: .running,
                        isFinished: false,
                        timestamp: timestamp
                    )))
                }

            case "collab_close_end", "collab_agent_closed":
                if let targetID = AdapterJSON.string(payload["receiver_thread_id"])
                    ?? AdapterJSON.string(payload["agent_id"])
                    ?? AdapterJSON.string(payload["call_id"])
                {
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: targetID,
                        status: .idle,
                        isFinished: true,
                        timestamp: timestamp
                    )))
                }

            case "collab_waiting_end":
                if let statuses = payload["statuses"] as? [String: Any] {
                    for (agentID, rawState) in statuses {
                        let statusStr: String
                        if let str = rawState as? String {
                            statusStr = str.lowercased()
                        } else if let dict = rawState as? [String: Any],
                                  let firstKey = dict.keys.first
                        {
                            statusStr = firstKey.lowercased()
                        } else {
                            continue
                        }
                        let isCompleted = statusStr.contains("complete")
                            || statusStr.contains("done")
                            || statusStr.contains("shutdown")
                            || statusStr.contains("error")
                        let isError = statusStr.contains("error") || statusStr.contains("fail")
                        events.append(.subagentUpsert(SubagentUpdate(
                            id: agentID,
                            status: isCompleted ? .idle : .running,
                            isFinished: isCompleted,
                            isError: isError,
                            timestamp: timestamp
                        )))
                    }
                }

            default:
                break
            }

        case "response_item":
            guard let payloadType = AdapterJSON.string(payload["type"]) else { return [] }
            switch payloadType {
            case "function_call":
                let name = AdapterJSON.string(payload["name"])?.lowercased() ?? ""
                let callID = AdapterJSON.string(payload["call_id"]) ?? state.nextSequenceID(prefix: "codex-sub")
                let args = AdapterJSON.parseEmbeddedJSON(payload["arguments"]) as? [String: Any] ?? [:]

                if Self.spawnToolNames.contains(name) {
                    let role = AdapterJSON.string(args["agent_type"])
                        ?? AdapterJSON.string(args["role"])
                        ?? AdapterJSON.string(args["nickname"])
                        ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.string(args["message"])
                            ?? AdapterJSON.string(args["task"])
                            ?? AdapterJSON.string(args["prompt"])
                            ?? AdapterJSON.string(args["description"])
                    )
                    state.trackedCalls[callID] = AdapterParseState.TrackedCall(
                        id: callID,
                        name: role,
                        task: task,
                        isAsync: name == "spawn_agent"
                    )
                    state.knownSubagentIDs.insert(callID)
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: callID,
                        name: role,
                        task: task,
                        status: .running,
                        isFinished: false,
                        timestamp: timestamp
                    )))
                } else if name == "close_agent" {
                    if let targetID = AdapterJSON.string(args["id"]) ?? AdapterJSON.string(args["agent_id"]) {
                        events.append(.subagentUpsert(SubagentUpdate(
                            id: targetID,
                            status: .idle,
                            isFinished: true,
                            timestamp: timestamp
                        )))
                    }
                } else if name == "send_input" {
                    if let targetID = AdapterJSON.string(args["id"]) ?? AdapterJSON.string(args["agent_id"]) {
                        let msg = AdapterJSON.compactSummary(AdapterJSON.string(args["message"]), maxLength: 60)
                        events.append(.subagentUpsert(SubagentUpdate(
                            id: targetID,
                            activity: msg,
                            status: .running,
                            isFinished: false,
                            timestamp: timestamp
                        )))
                    }
                }

            case "function_call_output":
                guard let callID = AdapterJSON.string(payload["call_id"]),
                      let tracked = state.trackedCalls[callID]
                else { return [] }

                if let outDict = AdapterJSON.parseEmbeddedJSON(payload["output"]) as? [String: Any],
                   let spawnedID = AdapterJSON.string(outDict["agent_id"])
                    ?? AdapterJSON.string(outDict["thread_id"])
                    ?? AdapterJSON.string(outDict["id"])
                {
                    let aliases = spawnedID == callID ? [] : [callID]
                    state.knownSubagentIDs.insert(spawnedID)
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: spawnedID,
                        aliasIDs: aliases,
                        name: AdapterJSON.string(outDict["nickname"]) ?? tracked.name,
                        task: tracked.task,
                        status: tracked.isAsync ? .running : .idle,
                        isFinished: !tracked.isAsync,
                        timestamp: timestamp
                    )))
                } else if !tracked.isAsync {
                    events.append(.subagentUpsert(SubagentUpdate(
                        id: tracked.agentID ?? callID,
                        aliasIDs: tracked.agentID == nil ? [] : [callID],
                        status: .idle,
                        isFinished: true,
                        timestamp: timestamp
                    )))
                }

            default:
                break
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
        guard let obj = AdapterJSON.parseObject(line),
              AdapterJSON.string(obj["type"]) == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              let payloadType = AdapterJSON.string(payload["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        switch payloadType {
        case "task_started":
            return [.subagentUpsert(SubagentUpdate(
                id: subagentID,
                status: .running,
                isFinished: false,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        case "exec_approval_request", "apply_patch_approval_request":
            return [.subagentUpsert(SubagentUpdate(
                id: subagentID,
                activity: "Waiting for approval",
                status: .waitingInput,
                isFinished: false,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        case "task_complete", "turn_aborted":
            return [.subagentUpsert(SubagentUpdate(
                id: subagentID,
                status: .idle,
                isFinished: true,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        default:
            return []
        }
    }

    public func discoverLatestTranscript(
        workingDirectory: String,
        claudeConfigDir _: String?,
        codexHomeDir: String?,
        homeDirectory: URL
    ) -> URL? {
        let baseDir: URL
        let trimmed = codexHomeDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            baseDir = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            baseDir = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        }
        let sessionsRoot = baseDir.appendingPathComponent("sessions", isDirectory: true)
        let targetCwd = AdapterJSON.normalizePath(workingDirectory)

        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        var candidates: [(url: URL, date: Date)] = []

        // Inspect today and the previous 2 days of `YYYY/MM/DD` directories (fast, bounded).
        for dayOffset in 0 ... 2 {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: now) else { continue }
            let comps = calendar.dateComponents([.year, .month, .day], from: day)
            guard let y = comps.year, let m = comps.month, let d = comps.day else { continue }
            let dayDir = sessionsRoot.appendingPathComponent(
                String(format: "%04d/%02d/%02d", y, m, d),
                isDirectory: true
            )
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dayDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files where file.pathExtension == "jsonl" {
                guard let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                      vals.isRegularFile == true,
                      let mod = vals.contentModificationDate
                else { continue }
                candidates.append((file, mod))
            }
        }

        for candidate in candidates.sorted(by: { $0.date > $1.date }).prefix(30) {
            if sessionMetaMatches(url: candidate.url, cwd: targetCwd) {
                return candidate.url
            }
        }
        return nil
    }

    private func sessionMetaMatches(url: URL, cwd: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 8192),
              let text = String(data: prefix, encoding: .utf8),
              let firstLine = text.split(whereSeparator: \.isNewline).first,
              let obj = AdapterJSON.parseObject(String(firstLine)),
              AdapterJSON.string(obj["type"]) == "session_meta",
              let payload = obj["payload"] as? [String: Any],
              let metaCwd = AdapterJSON.string(payload["cwd"])
        else { return false }
        return AdapterJSON.normalizePath(metaCwd) == cwd
    }
}
