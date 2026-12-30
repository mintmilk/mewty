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
        func directory(_ cwd: String) -> URL {
            context.agentDirectory
                .appendingPathComponent("sessions", isDirectory: true)
                .appendingPathComponent(Self.projectDirectoryName(for: cwd), isDirectory: true)
        }

        let target: URL
        if let path = context.sessionPath {
            let expanded = PathUtils.expandTilde(path)
            guard !expanded.isEmpty else { return nil }
            let cwd = URL(fileURLWithPath: context.workingDirectory, isDirectory: true)
            target = URL(fileURLWithPath: expanded, relativeTo: cwd).standardizedFileURL
            guard TranscriptFilter.dates(of: target) != nil else { return nil }
        } else if context.isExactSessionID {
            guard let prefix = context.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prefix.isEmpty
            else { return nil }
            // Resolve the ID/prefix before checking ownership. An occupied match still makes a prefix ambiguous.
            var seenCanonicalPaths = Set<String>()
            let candidates = PathUtils.spellings(of: context.workingDirectory)
                .flatMap { TranscriptFileSearch.logs(in: directory($0)) }
                .filter { url in
                    let canonical = PathUtils.canonicalPath(url.path)
                    guard !canonical.isEmpty, seenCanonicalPaths.insert(canonical).inserted else { return false }
                    return TranscriptFilter.dates(of: url) != nil
                }
            let exactMatches = candidates.filter { sessionID(forMainTranscriptPath: $0.path) == prefix }
            if exactMatches.count == 1, let match = exactMatches.first {
                target = match
            } else if exactMatches.count > 1 {
                return nil
            } else {
                let prefixMatches = candidates.filter {
                    sessionID(forMainTranscriptPath: $0.path)?.hasPrefix(prefix) == true
                }
                guard prefixMatches.count == 1, let match = prefixMatches.first else { return nil }
                target = match
            }
        } else {
            return TranscriptFileSearch.find(for: context, in: directory)
        }
        return TranscriptFilter(context).isOccupied(target) ? nil : target
    }

    /// Pi names a log `<time>_<session ID>.jsonl`.
    public func sessionID(forMainTranscriptPath mainPath: String) -> String? {
        let name = URL(fileURLWithPath: mainPath).deletingPathExtension().lastPathComponent
        let id = name.trimmingPrefix(#/\d{4}-\d{2}-\d{2}(?:T[^_]*)?_/#)
        return id.isEmpty ? nil : String(id)
    }

    static func projectDirectoryName(for workingDirectory: String) -> String {
        let path = PathUtils.normalize(workingDirectory)
        let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return "--\(relative.replacingOccurrences(of: "/", with: "-"))--"
    }

    static func prompt(in record: [String: Any]) -> PromptHistoryEntry? {
        guard record["type"] as? String == "message",
              let message = record["message"] as? [String: Any],
              message["role"] as? String == "user",
              let text = PromptRecord.text(in: message["content"])
        else { return nil }
        return PromptRecord.entry(
            .pi,
            text: text,
            ids: [record["id"]],
            timestamp: AdapterJSON.parseTimestamp(record["timestamp"])
                ?? AdapterJSON.parseTimestamp(message["timestamp"])
        )
    }

    // MARK: - Unified State Parsing

    fileprivate static let terminalStopReasons: Set<String> = [
        "stop", "end_turn", "length", "error", "aborted",
    ]

    /// Parses an explicit subagent `state` field, returning `nil` when omitted or empty so
    /// activity-only `subagent_update` records never regress `.waitingInput` or `.finished`
    /// subagents back to `.running`.
    fileprivate static func parseSubagentState(_ raw: String?) -> SubagentChange? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty
        else {
            return nil
        }
        switch normalized {
        case "done", "completed", "finished", "stopped", "idle":
            return .finished(isError: false)
        case "error", "failed", "aborted", "cancelled", "canceled":
            return .finished(isError: true)
        case "waiting_input", "waiting", "blocked", "needs_input":
            return .waitingInput
        default:
            return .started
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

    func parseMainTranscriptLine(_ line: String) -> [LogStreamEvent] {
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
                if let prompt = PiLogAdapter.prompt(in: obj) {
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
                } else if stopReason == "aborted" {
                    events.append(.sessionTurnCancelled)
                } else if stopReason == "error" {
                    events.append(.sessionRequestFailed)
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

            guard let customType,
                  ["subagent_start", "subagent_stop", "subagent_update"].contains(customType)
            else { break }

            let reported = PiLogAdapter.parseSubagentState(AdapterJSON.string(data["state"]))
            let isError = explicitError ?? (reported == .finished(isError: true))
            let change: SubagentChange? = switch reported {
            case _ where isError || customType == "subagent_stop": .finished(isError: isError)
            case .finished: .finished(isError: isError)
            case nil where customType == "subagent_start": .started
            // Still nil for an update without a `state`, which only carries details.
            default: reported
            }
            events.append(.subagentUpsert(SubagentUpdate(
                id: id,
                name: name,
                task: task,
                activity: activity,
                change: change,
                timestamp: timestamp
            )))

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
