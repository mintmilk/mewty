import Foundation

/// Log adapter for OpenAI Codex CLI transcripts (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`).
///
/// Tracks:
/// - `event_msg`: `task_started`, `task_complete`, `turn_aborted`,
///   `exec_approval_request`, `apply_patch_approval_request`, `user_message`,
///   and `collab_agent_*` / `collab_waiting_end` events.
/// - `response_item`: `function_call` (`spawn_agent` / `subagent` / `agent` / `task` /
///   `send_input` / `close_agent`), `function_call_output` correlation (including spawn failures),
///   and single-pass user prompt extraction.
public struct CodexLogAdapter: AgentLogAdapter {
    public let agentKind: AgentKind = .codex

    fileprivate static let spawnToolNames: Set<String> = [
        "spawn_agent", "agent", "subagent", "task", "delegate",
    ]

    public init() {}

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        CodexSessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        guard line.contains("\"event_msg\""),
              let obj = AdapterJSON.parseObject(line),
              AdapterJSON.string(obj["type"]) == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              let payloadType = AdapterJSON.string(payload["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        switch payloadType {
        case "task_started":
            return [.subagentUpsert(.started(
                id: subagentID,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        case "exec_approval_request", "apply_patch_approval_request":
            return [.subagentUpsert(.waitingInput(
                id: subagentID,
                activity: "Waiting for approval",
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        case "task_complete", "turn_aborted":
            return [.subagentUpsert(.finished(
                id: subagentID,
                isError: payloadType == "turn_aborted",
                transcriptPath: transcriptPath,
                timestamp: timestamp
            ))]
        default:
            return []
        }
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        let baseDir: URL
        let trimmed = context.codexHomeDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            let expanded = PathUtils.expandTilde(trimmed, homeDirectory: context.homeDirectory)
            baseDir = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            baseDir = context.homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        }

        let sessionsRoot = baseDir.appendingPathComponent("sessions", isDirectory: true)
        let canonicalTarget = AdapterJSON.canonicalPath(context.workingDirectory)
        let normalizedTarget = AdapterJSON.normalizePath(context.workingDirectory)
        let excludedCanonical = Set(
            context.excludedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty }
        )
        let minModDate = context.minimumModificationDate
        let minCreationDate = context.minimumCreationDate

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
                includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files where file.pathExtension == "jsonl" {
                if !excludedCanonical.isEmpty {
                    let canonicalFile = PathUtils.canonicalPath(file.path)
                    if excludedCanonical.contains(canonicalFile) {
                        continue
                    }
                }
                guard let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]),
                      vals.isRegularFile == true,
                      let mod = vals.contentModificationDate
                else { continue }
                if let minModDate, mod < minModDate {
                    continue
                }
                if let minCreationDate, let created = vals.creationDate, created < minCreationDate {
                    continue
                }
                candidates.append((file, mod))
            }
        }

        for candidate in candidates.sorted(by: { $0.date > $1.date }).prefix(30) {
            if Self.sessionMetaMatches(
                url: candidate.url,
                canonicalCwd: canonicalTarget,
                normalizedCwd: normalizedTarget
            ) {
                return candidate.url
            }
        }
        return nil
    }

    /// Reads up to 8KB, slices up to the first `0x0A` newline BEFORE UTF-8 decoding (preventing
    /// multi-byte split failures at the 8KB mark), and matches canonicalized CWD paths.
    private static func sessionMetaMatches(
        url: URL,
        canonicalCwd: String,
        normalizedCwd: String
    ) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 8192), !prefix.isEmpty else {
            return false
        }

        let firstLineData: Data
        if let nlIndex = prefix.firstIndex(of: 0x0A) {
            firstLineData = prefix[prefix.startIndex ..< nlIndex]
        } else {
            firstLineData = prefix
        }

        let firstLine = String(decoding: firstLineData, as: UTF8.self)
        guard let obj = AdapterJSON.parseObject(firstLine),
              AdapterJSON.string(obj["type"]) == "session_meta",
              let payload = obj["payload"] as? [String: Any],
              let metaCwd = AdapterJSON.string(payload["cwd"])
        else { return false }

        // Never bind a child subagent rollout as a main tab session transcript.
        if AdapterJSON.firstString(in: payload, keys: ["parent_thread_id", "parentThreadId"]) != nil
            || AdapterJSON.bool(payload["is_subagent"]) == true
            || AdapterJSON.string(payload["source"])?.lowercased() == "subagent"
        {
            return false
        }

        let metaCanonical = AdapterJSON.canonicalPath(metaCwd)
        let metaNormalized = AdapterJSON.normalizePath(metaCwd)
        return (!canonicalCwd.isEmpty && metaCanonical == canonicalCwd)
            || (!normalizedCwd.isEmpty && metaNormalized == normalizedCwd)
    }
}

// MARK: - Stateful Per-Session Parser

private final class CodexSessionParser: AgentSessionParser, @unchecked Sendable {
    private struct TrackedCall {
        let id: String
        var name: String?
        var task: String?
        var isAsync: Bool
    }

    let agentKind: AgentKind = .codex
    let mainTranscriptPath: String

    private var trackedCalls: [String: TrackedCall] = [:]
    private var lastEmittedUserPrompt: (preview: String, timestamp: Date)?
    private var sequence: Int = 0

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String, extractPrompts: Bool) -> [LogStreamEvent] {
        if !line.contains("\"event_msg\"") && !line.contains("\"response_item\"") {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"]),
              let payload = obj["payload"] as? [String: Any]
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        // Single-pass user prompt extraction on the already-parsed JSON dict.
        // Codex rollouts frequently emit both `response_item` (role=user) and `event_msg`
        // (user_message) back-to-back for the exact same user turn; deduplicate pairs within 2s.
        if extractPrompts,
           let prompt = PromptTranscriptReader.extractPrompt(fromObject: obj, agentKind: .codex)
        {
            let isBackToBackDuplicate: Bool
            if let last = lastEmittedUserPrompt,
               last.preview == prompt.preview,
               abs(prompt.timestamp.timeIntervalSince(last.timestamp)) <= 2.0
            {
                isBackToBackDuplicate = true
            } else {
                isBackToBackDuplicate = false
            }

            if !isBackToBackDuplicate {
                lastEmittedUserPrompt = (prompt.preview, prompt.timestamp)
                events.append(.userPrompt(prompt))
            }
        }

        switch type {
        case "event_msg":
            guard let payloadType = AdapterJSON.string(payload["type"]) else { return events }
            switch payloadType {
            case "task_started":
                events.append(.sessionStatus(.running))

            case "task_complete", "turn_aborted":
                events.append(.sessionStatus(.idle))

            case "exec_approval_request", "apply_patch_approval_request":
                events.append(.sessionStatus(.waitingInput))

            case "collab_agent_spawn_begin", "collab_agent_spawn_end", "agent_spawned":
                let callID = AdapterJSON.string(payload["call_id"])
                let primaryID = AdapterJSON.firstString(
                    in: payload,
                    keys: ["new_thread_id", "agent_id", "receiver_thread_id", "call_id"]
                )
                if let primaryID {
                    let aliases = (callID != nil && callID != primaryID) ? [callID!] : []
                    let name = AdapterJSON.firstString(
                        in: payload,
                        keys: ["new_agent_nickname", "new_agent_role", "agent_role", "agent_type"]
                    ) ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.firstString(in: payload, keys: ["prompt", "message"])
                    )
                    let isProvisional = (primaryID == callID && AdapterJSON.string(payload["new_thread_id"]) == nil && AdapterJSON.string(payload["agent_id"]) == nil)
                    events.append(.subagentUpsert(.started(
                        id: primaryID,
                        aliasIDs: aliases,
                        name: name,
                        task: task,
                        isProvisional: isProvisional,
                        timestamp: timestamp
                    )))
                }

            case "collab_close_end", "collab_agent_closed":
                if let targetID = AdapterJSON.firstString(
                    in: payload,
                    keys: ["receiver_thread_id", "agent_id", "call_id"]
                ) {
                    events.append(.subagentUpsert(.finished(
                        id: targetID,
                        timestamp: timestamp
                    )))
                }

            case "collab_waiting_end":
                if let statuses = payload["statuses"] as? [String: Any] {
                    for agentID in statuses.keys.sorted() {
                        guard let rawState = statuses[agentID],
                              let statusStr = Self.extractCollabStatusString(from: rawState)
                        else { continue }

                        let isError = statusStr.contains("error")
                            || statusStr.contains("fail")
                            || statusStr.contains("abort")
                            || statusStr.contains("timeout")
                            || statusStr.contains("timed_out")
                        let isCompleted = isError
                            || statusStr.contains("complete")
                            || statusStr.contains("done")
                            || statusStr.contains("shutdown")
                            || statusStr.contains("closed")
                            || statusStr.contains("cancel")

                        if isCompleted {
                            events.append(.subagentUpsert(.finished(
                                id: agentID,
                                isError: isError,
                                timestamp: timestamp
                            )))
                        } else {
                            events.append(.subagentUpsert(.activity(
                                id: agentID,
                                timestamp: timestamp
                            )))
                        }
                    }
                }

            default:
                break
            }

        case "response_item":
            guard let payloadType = AdapterJSON.string(payload["type"]) else { return events }
            switch payloadType {
            case "function_call":
                let name = AdapterJSON.string(payload["name"])?.lowercased() ?? ""
                let callID = AdapterJSON.string(payload["call_id"]) ?? nextSequenceID(prefix: "codex-sub")
                let args = AdapterJSON.parseEmbeddedJSON(payload["arguments"]) as? [String: Any] ?? [:]

                if CodexLogAdapter.spawnToolNames.contains(name) {
                    let role = AdapterJSON.firstString(in: args, keys: ["agent_type", "role", "nickname"])
                        ?? "Subagent"
                    let task = AdapterJSON.compactSummary(
                        AdapterJSON.firstString(in: args, keys: ["message", "task", "prompt", "description"])
                    )
                    trackedCalls[callID] = TrackedCall(
                        id: callID,
                        name: role,
                        task: task,
                        isAsync: name == "spawn_agent"
                    )
                    events.append(.subagentUpsert(.started(
                        id: callID,
                        name: role,
                        task: task,
                        isProvisional: true,
                        timestamp: timestamp
                    )))
                } else if name == "close_agent" {
                    if let targetID = AdapterJSON.firstString(in: args, keys: ["id", "agent_id"]) {
                        events.append(.subagentUpsert(.finished(id: targetID, timestamp: timestamp)))
                    }
                } else if name == "send_input" {
                    if let targetID = AdapterJSON.firstString(in: args, keys: ["id", "agent_id"]) {
                        let msg = AdapterJSON.compactSummary(AdapterJSON.string(args["message"]), maxLength: 60)
                        events.append(.subagentUpsert(.activity(
                            id: targetID,
                            activity: msg,
                            timestamp: timestamp
                        )))
                    }
                }

            case "function_call_output":
                guard let callID = AdapterJSON.string(payload["call_id"]),
                      let tracked = trackedCalls[callID]
                else { return events }

                let rawOutput = payload["output"]
                let outDict = AdapterJSON.parseEmbeddedJSON(rawOutput) as? [String: Any]
                let outputIsError = Self.outputIndicatesError(payload: payload, outDict: outDict, rawOutput: rawOutput)

                if let outDict,
                   let spawnedID = AdapterJSON.firstString(in: outDict, keys: ["agent_id", "thread_id", "id"])
                {
                    let aliases = spawnedID == callID ? [] : [callID]
                    let nickname = AdapterJSON.string(outDict["nickname"]) ?? tracked.name
                    trackedCalls.removeValue(forKey: callID)
                    if tracked.isAsync && !outputIsError {
                        events.append(.subagentUpsert(.started(
                            id: spawnedID,
                            aliasIDs: aliases,
                            name: nickname,
                            task: tracked.task,
                            isProvisional: false,
                            timestamp: timestamp
                        )))
                    } else {
                        events.append(.subagentUpsert(.finished(
                            id: spawnedID,
                            aliasIDs: aliases,
                            name: nickname,
                            task: tracked.task,
                            isError: outputIsError,
                            timestamp: timestamp
                        )))
                    }
                } else if !tracked.isAsync || outputIsError {
                    // Either a synchronous call completed, or an async `spawn_agent` failed without
                    // returning an agent/thread ID — never leave a failed spawn stuck `.running`.
                    trackedCalls.removeValue(forKey: callID)
                    events.append(.subagentUpsert(.finished(
                        id: callID,
                        name: tracked.name,
                        task: tracked.task,
                        isError: outputIsError,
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

    private func nextSequenceID(prefix: String) -> String {
        sequence += 1
        return "\(prefix)-\(sequence)"
    }

    /// Deterministic status extraction for `collab_waiting_end`: prefers explicit `"status"` /
    /// `"state"` / `"type"` / `"kind"` keys, falling back to single-key externally-tagged enum
    /// objects (never reading a random key from a multi-key dictionary).
    private static func extractCollabStatusString(from rawState: Any) -> String? {
        if let str = AdapterJSON.string(rawState) {
            return str.lowercased()
        }
        if let dict = rawState as? [String: Any] {
            if let explicit = AdapterJSON.firstString(in: dict, keys: ["status", "state", "type", "kind"]) {
                return explicit.lowercased()
            }
            if dict.count == 1, let onlyKey = dict.keys.first {
                return onlyKey.lowercased()
            }
        }
        return nil
    }

    private static func outputIndicatesError(
        payload: [String: Any],
        outDict: [String: Any]?,
        rawOutput: Any?
    ) -> Bool {
        if AdapterJSON.bool(payload["is_error"]) == true {
            return true
        }
        if let outDict {
            if AdapterJSON.bool(outDict["is_error"]) == true || AdapterJSON.bool(outDict["error"]) == true {
                return true
            }
            if AdapterJSON.string(outDict["error"]) != nil {
                return true
            }
            if let status = AdapterJSON.firstString(in: outDict, keys: ["status", "state"])?.lowercased(),
               status == "error" || status == "failed" || status == "aborted"
            {
                return true
            }
            return false
        }
        if let text = AdapterJSON.string(rawOutput)?.lowercased() {
            return text.hasPrefix("error")
                || text.hasPrefix("failed")
                || text.contains("failed to spawn")
                || text.contains("cannot spawn")
        }
        return false
    }
}
